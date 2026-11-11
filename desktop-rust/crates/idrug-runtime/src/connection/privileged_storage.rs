//! Elevated runtime/configs must never be executed from caller-writable paths.
use super::{
    bundle::{CoreBundle, WorkDir},
    ConnectionError, Result,
};
use std::{
    io::Write,
    os::windows::ffi::OsStrExt,
    path::{Path, PathBuf},
    ptr::null_mut,
};
use windows_sys::Win32::{
    Foundation::LocalFree,
    Security::{Authorization::*, *},
    Storage::FileSystem::CreateDirectoryW,
    System::Com::CoTaskMemFree,
    UI::Shell::{FOLDERID_ProgramData, SHGetKnownFolderPath},
};
const ADMIN_SDDL: &str = "O:BAG:BAD:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)";
fn wide(value: &std::ffi::OsStr) -> Vec<u16> {
    value.encode_wide().chain(Some(0)).collect()
}
fn create(path: &Path) -> Result<()> {
    unsafe {
        let mut sd = null_mut();
        let text = wide(std::ffi::OsStr::new(ADMIN_SDDL));
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(
            text.as_ptr(),
            SDDL_REVISION_1,
            &mut sd,
            null_mut(),
        ) == 0
        {
            return Err(ConnectionError::Storage);
        }
        let sa = SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: sd,
            bInheritHandle: 0,
        };
        let name = wide(path.as_os_str());
        let ok = CreateDirectoryW(name.as_ptr(), &sa);
        LocalFree(sd);
        if ok == 0 && !path.is_dir() {
            return Err(ConnectionError::Storage);
        }
        verify_directory(path)
    }
}
fn verify_directory(path: &Path) -> Result<()> {
    use std::os::windows::fs::MetadataExt;
    let metadata = path
        .symlink_metadata()
        .map_err(|_| ConnectionError::Storage)?;
    if !metadata.is_dir() || metadata.file_attributes() & 0x400 != 0 {
        return Err(ConnectionError::Storage);
    }
    unsafe {
        let name = wide(path.as_os_str());
        let mut owner = null_mut();
        let mut dacl = null_mut();
        let mut sd = null_mut();
        if GetNamedSecurityInfoW(
            name.as_ptr(),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            &mut owner,
            null_mut(),
            &mut dacl,
            null_mut(),
            &mut sd,
        ) != 0
        {
            return Err(ConnectionError::Storage);
        }
        let result = (|| {
            let mut sid = null_mut();
            if ConvertSidToStringSidW(owner, &mut sid) == 0 {
                return Err(ConnectionError::Storage);
            }
            let mut n = 0;
            while *sid.add(n) != 0 {
                n += 1;
            }
            let owner = String::from_utf16_lossy(std::slice::from_raw_parts(sid, n));
            LocalFree(sid.cast());
            if owner != "S-1-5-32-544" || dacl.is_null() {
                return Err(ConnectionError::Storage);
            }
            let mut control = 0;
            let mut rev = 0;
            if GetSecurityDescriptorControl(sd, &mut control, &mut rev) == 0
                || control & SE_DACL_PROTECTED == 0
            {
                return Err(ConnectionError::Storage);
            }
            for i in 0..(*dacl).AceCount {
                let mut ace = null_mut();
                if GetAce(dacl, i as u32, &mut ace) == 0 {
                    return Err(ConnectionError::Storage);
                }
                let allowed = &*ace.cast::<ACCESS_ALLOWED_ACE>();
                if allowed.Header.AceType != 0 {
                    return Err(ConnectionError::Storage);
                }
                let mut sid = null_mut();
                if ConvertSidToStringSidW(
                    (&allowed.SidStart as *const u32).cast_mut().cast(),
                    &mut sid,
                ) == 0
                {
                    return Err(ConnectionError::Storage);
                }
                let mut n = 0;
                while *sid.add(n) != 0 {
                    n += 1;
                }
                let text = String::from_utf16_lossy(std::slice::from_raw_parts(sid, n));
                LocalFree(sid.cast());
                if !matches!(text.as_str(), "S-1-5-32-544" | "S-1-5-18") {
                    return Err(ConnectionError::Storage);
                }
            }
            Ok(())
        })();
        LocalFree(sd);
        result
    }
}
pub(super) fn stage(
    bundle: &CoreBundle,
    document: &serde_json::Value,
) -> Result<(WorkDir, CoreBundle, PathBuf)> {
    let program_data = unsafe {
        let mut path = null_mut();
        if SHGetKnownFolderPath(&FOLDERID_ProgramData, 0, null_mut(), &mut path) < 0 {
            return Err(ConnectionError::Storage);
        }
        let mut n = 0;
        while *path.add(n) != 0 {
            n += 1;
        }
        let result = PathBuf::from(String::from_utf16_lossy(std::slice::from_raw_parts(
            path, n,
        )));
        CoTaskMemFree(path.cast());
        result
    };
    let root = program_data.join("iDRUG Connections Rust");
    create(&root)?;
    let cores_dir = root.join("cores");
    create(&cores_dir)?;
    for name in [
        "xray.exe",
        "sing-box.exe",
        "idrug-probe.exe",
        "wintun.dll",
        "geoip.dat",
        "geosite.dat",
    ] {
        let src = bundle.path(name);
        let dst = cores_dir.join(name);
        let src_meta = std::fs::metadata(&src).map_err(|_| ConnectionError::Integrity)?;
        let needs_copy = match std::fs::metadata(&dst) {
            Ok(dst_meta) => dst_meta.len() != src_meta.len(),
            Err(_) => true,
        };
        if needs_copy {
            let temp_path = cores_dir.join(format!("{name}.tmp"));
            let mut input = std::fs::File::open(&src).map_err(|_| ConnectionError::Integrity)?;
            let mut output = std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .open(&temp_path)
                .map_err(|_| ConnectionError::Storage)?;
            std::io::copy(&mut input, &mut output).map_err(|_| ConnectionError::Storage)?;
            output
                .flush()
                .and_then(|_| output.sync_all())
                .map_err(|_| ConnectionError::Storage)?;
            drop(output);
            std::fs::rename(&temp_path, &dst).map_err(|_| ConnectionError::Storage)?;
        }
    }
    let protected = CoreBundle::new(cores_dir)?;
    protected.verify()?;
    let mut random = [0; 16];
    getrandom::fill(&mut random).map_err(|_| ConnectionError::Random)?;
    let session_path = root.join(format!(
        "session-{}",
        random
            .iter()
            .map(|v| format!("{v:02x}"))
            .collect::<String>()
    ));
    create(&session_path)?;
    let work = WorkDir { path: session_path };
    let config = work.write("tun.json", document)?;
    Ok((work, protected, config))
}
