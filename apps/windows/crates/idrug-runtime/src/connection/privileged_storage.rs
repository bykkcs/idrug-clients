//! Elevated runtime/configs must never be executed from caller-writable paths.
use super::{
    bundle::{CoreBundle, WorkDir},
    ConnectionError, Result,
};
use std::{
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
        if ok == 0 && !path.is_dir() {
            LocalFree(sd);
            return Err(ConnectionError::Storage);
        }
        if verify_directory(path).is_ok() {
            LocalFree(sd);
            return Ok(());
        }
        // Repair existing directory ACLs/owner if created by an earlier installer or OS default
        let mut owner = null_mut();
        let mut defaulted_owner = 0;
        let mut dacl = null_mut();
        let mut present = 0;
        let mut defaulted_dacl = 0;
        if GetSecurityDescriptorOwner(sd, &mut owner, &mut defaulted_owner) != 0
            && GetSecurityDescriptorDacl(sd, &mut present, &mut dacl, &mut defaulted_dacl) != 0
        {
            let _ = SetNamedSecurityInfoW(
                name.as_ptr(),
                SE_FILE_OBJECT,
                OWNER_SECURITY_INFORMATION
                    | DACL_SECURITY_INFORMATION
                    | PROTECTED_DACL_SECURITY_INFORMATION,
                owner,
                null_mut(),
                dacl,
                null_mut(),
            );
        }
        LocalFree(sd);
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
fn program_data_root() -> Result<PathBuf> {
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
    Ok(program_data.join("iDRUG Connections"))
}
pub(super) fn prestage(bundle: &CoreBundle) -> Result<CoreBundle> {
    let root = program_data_root()?;
    create(&root)?;
    let cores_dir = root.join("cores");
    create(&cores_dir)?;
    bundle.stage_into(&cores_dir)?;
    let protected = CoreBundle::new(cores_dir)?;
    protected.verify()?;
    Ok(protected)
}
pub(super) fn stage(
    bundle: &CoreBundle,
    document: &serde_json::Value,
) -> Result<(WorkDir, CoreBundle, PathBuf)> {
    let root = program_data_root()?;
    let protected = prestage(bundle)?;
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
