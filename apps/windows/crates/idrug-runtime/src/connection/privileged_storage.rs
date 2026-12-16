//! Elevated runtime/configs must never be executed from caller-writable paths.
use super::{
    bundle::{verify_file, CoreBundle, WorkDir},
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
// Cache identity follows the actual TUN binaries. Updating only the GUI or
// the geodata must not produce a fresh executable path on Windows.
fn cache_name() -> Result<String> {
    use sha2::{Digest, Sha256};
    let pins: serde_json::Value =
        serde_json::from_str(include_str!("../../../../resources/windows-cores.json"))
            .map_err(|_| ConnectionError::Integrity)?;
    let pin = |v: &serde_json::Value| {
        v.as_str()
            .filter(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
            .map(str::to_owned)
            .ok_or(ConnectionError::Integrity)
    };
    let xray = pin(&pins["xray"]["sha256"])?;
    let wintun = pin(&pins["wintunSha256"])?;
    Ok(format!(
        "tun-{:x}",
        Sha256::digest(format!("{xray}{wintun}").as_bytes())
    ))
}

fn legacy_version(name: &str) -> Option<[u32; 3]> {
    let mut fields = name.strip_prefix("official-cores-")?.split('.');
    let mut version = [0; 3];
    for part in &mut version {
        let text = fields.next()?;
        if text.is_empty() || !text.bytes().all(|c| c.is_ascii_digit()) {
            return None;
        }
        *part = text.parse().ok()?;
    }
    fields.next().is_none().then_some(version)
}

fn verified_cache(dir: &Path) -> Result<CoreBundle> {
    use std::os::windows::fs::MetadataExt;
    verify_directory(dir)?;
    for name in ["xray.exe", "wintun.dll"] {
        let meta = dir
            .join(name)
            .symlink_metadata()
            .map_err(|_| ConnectionError::Integrity)?;
        if !meta.is_file() || meta.file_attributes() & 0x400 != 0 {
            return Err(ConnectionError::Integrity);
        }
    }
    let cache = CoreBundle::new(dir.to_path_buf())?;
    cache.verify_tun_files()?;
    Ok(cache)
}

// Only inspect a legacy directory below the previously verified ProgramData root.
// Keep the original path so Windows can reuse the existing executable mapping.
fn legacy_cache(root: &Path) -> Option<CoreBundle> {
    let entry = std::fs::read_dir(root)
        .ok()?
        .flatten()
        .filter_map(|entry| {
            let version = legacy_version(entry.file_name().to_str()?)?;
            Some((version, entry.path()))
        })
        .max_by_key(|item| item.0)?;
    verified_cache(&entry.1).ok()
}

// Update only in an ACL-verified cache, under the exclusive broker lock.
// Never truncate a pre-existing temp file, follow a reparse point, or publish a
// partially copied binary. A crash between files is recoverable on next use.
fn stage_member(src: &Path, dst: &Path, expected: &str) -> Result<()> {
    use std::os::windows::fs::MetadataExt;
    match dst.symlink_metadata() {
        Ok(meta) if !meta.is_file() || meta.file_attributes() & 0x400 != 0 => {
            return Err(ConnectionError::Integrity)
        }
        Ok(_) if verify_file(dst, expected).is_ok() => return Ok(()),
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(_) => return Err(ConnectionError::Storage),
    }
    let mut nonce = [0u8; 16];
    getrandom::fill(&mut nonce).map_err(|_| ConnectionError::Random)?;
    let temp = dst.with_extension(format!("{:032x}.new", u128::from_le_bytes(nonce)));
    let mut input = std::fs::File::open(src).map_err(|_| ConnectionError::Integrity)?;
    let mut output = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&temp)
        .map_err(|_| ConnectionError::Storage)?;
    let stage = (|| {
        std::io::copy(&mut input, &mut output).map_err(|_| ConnectionError::Storage)?;
        output
            .flush()
            .and_then(|_| output.sync_all())
            .map_err(|_| ConnectionError::Storage)?;
        drop(output);
        drop(verify_file(&temp, expected)?);
        std::fs::rename(&temp, dst).map_err(|_| ConnectionError::Storage)
    })();
    if stage.is_err() {
        let _ = std::fs::remove_file(&temp);
    }
    stage
}

pub(super) fn prepare_cores(bundle: &CoreBundle) -> Result<(PathBuf, CoreBundle, bool)> {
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
    let root = program_data.join("iDRUG Connections");
    create(&root)?;
    WorkDir::prune(&root, |dir| verify_directory(dir).is_ok());
    let cores_dir = root.join(cache_name()?);
    if cores_dir
        .try_exists()
        .map_err(|_| ConnectionError::Storage)?
    {
        // A verified complete bundle can be reused. A partially staged directory
        // is completed by the normal copy path following this check.
        verify_directory(&cores_dir)?;
        if cores_dir.join("xray.exe").is_file() && cores_dir.join("wintun.dll").is_file() {
            match verified_cache(&cores_dir) {
                Ok(cache) => return Ok((root, cache, true)),
                Err(ConnectionError::Integrity) => {} // verify and repair regular files below
                Err(e) => return Err(e),
            }
        }
    } else if let Some(previous) = legacy_cache(&root) {
        return Ok((root, previous, true));
    }
    create(&cores_dir)?;
    bundle.verify_tun_files()?;
    let manifest: serde_json::Value =
        serde_json::from_str(include_str!("../../../../resources/windows-cores.json"))
            .map_err(|_| ConnectionError::Integrity)?;
    for (name, key) in [
        ("xray.exe", "/xray/sha256"),
        ("wintun.dll", "/wintunSha256"),
    ] {
        let expected = manifest
            .pointer(key)
            .and_then(|v| v.as_str())
            .ok_or(ConnectionError::Integrity)?;
        stage_member(&bundle.path(name), &cores_dir.join(name), expected)?;
    }
    let protected = verified_cache(&cores_dir)?;
    Ok((root, protected, false))
}

pub(super) fn stage_config(
    root: &Path,
    document: &serde_json::Value,
) -> Result<(WorkDir, PathBuf)> {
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
    let work = WorkDir::from_private(session_path)?;
    let config = work.write("tun.json", document)?;
    Ok((work, config))
}

#[cfg(test)]
mod cache_tests {
    use super::*;
    #[test]
    fn rechecks_content_and_never_promotes_a_bad_cache_replacement() {
        use sha2::{Digest, Sha256};
        let work = WorkDir::create(&std::env::temp_dir()).unwrap();
        let src = work.path.join("core.json");
        let dst = work.path.join("profile.json");
        let expected = format!("{:x}", Sha256::digest(b"okay"));
        std::fs::write(&src, b"fake").unwrap();
        std::fs::write(&dst, b"old!").unwrap();
        assert_eq!(
            stage_member(&src, &dst, &expected),
            Err(ConnectionError::Integrity)
        );
        assert_eq!(std::fs::read(&dst).unwrap(), b"old!");
        assert_eq!(std::fs::read_dir(&work.path).unwrap().count(), 3);
        std::fs::write(&src, b"okay").unwrap();
        stage_member(&src, &dst, &expected).unwrap();
        assert_eq!(std::fs::read(&dst).unwrap(), b"okay");
        std::fs::remove_file(&src).unwrap();
        stage_member(&src, &dst, &expected).unwrap();
    }
    #[test]
    fn legacy_cache_names_are_strict_and_sorted_by_numeric_version() {
        assert!(legacy_version("official-cores-0.10.0") > legacy_version("official-cores-0.3.6"));
        for bad in [
            "session-1",
            "official-cores-..",
            "official-cores-1.2.3.4",
            "official-cores-0.+2.1",
            "official-cores-0.3.6.tmp",
        ] {
            assert_eq!(legacy_version(bad), None);
        }
        assert_eq!(cache_name().unwrap().len(), 68);
    }
    #[test]
    #[ignore = "read-only check of an existing protected runtime installation"]
    fn previous_release_can_only_be_reused_with_the_current_pins() {
        let root = PathBuf::from(std::env::var_os("IDRUG_TEST_PROTECTED_ROOT").unwrap());
        verify_directory(&root).unwrap();
        let legacy = std::fs::read_dir(&root)
            .unwrap()
            .flatten()
            .filter_map(|entry| Some((legacy_version(entry.file_name().to_str()?)?, entry.path())))
            .max_by_key(|v| v.0)
            .expect("a previous installation");
        let probe = CoreBundle::new(legacy.1).unwrap();
        let compatible = probe.verify_tun_files().is_ok();
        let cache = legacy_cache(&root);
        assert_eq!(cache.is_some(), compatible);
        if let Some(selected) = cache {
            assert_eq!(selected.root, probe.root);
            assert_eq!(
                selected.root.parent().unwrap(),
                root.canonicalize().unwrap()
            );
        }
    }
}
