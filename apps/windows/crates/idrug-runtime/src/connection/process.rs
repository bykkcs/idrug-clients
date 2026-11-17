//! OS-owned process trees: suspended assignment on Windows, process groups on Unix.
use super::{ConnectionError, Result};
use std::{path::Path, time::Duration};

#[cfg(any(windows, test))]
fn clean_windows_path(p: &Path) -> std::ffi::OsString {
    if let Some(s) = p.to_str() {
        if let Some(stripped) = s.strip_prefix(r"\\?\") {
            return std::ffi::OsString::from(stripped);
        }
    }
    p.as_os_str().to_owned()
}

/// Xray checks the dotted flag before its uppercase alias. Pin both in the
/// child only: inherited settings from another VPN must not redirect verified
/// GeoIP/GeoSite reads, and process-wide set_var would race concurrent starts.
#[cfg(any(windows, test))]
fn asset_environment(
    inherited: impl IntoIterator<Item = (std::ffi::OsString, std::ffi::OsString)>,
    assets: &Path,
) -> Vec<(std::ffi::OsString, std::ffi::OsString)> {
    let clean_assets = clean_windows_path(assets);
    let mut environment = inherited
        .into_iter()
        .filter(|(key, _)| {
            !key.eq_ignore_ascii_case("XRAY_LOCATION_ASSET")
                && !key.eq_ignore_ascii_case("xray.location.asset")
        })
        .collect::<Vec<_>>();
    for key in ["XRAY_LOCATION_ASSET", "xray.location.asset"] {
        environment.push((key.into(), clean_assets.clone()));
    }
    environment.sort_by_cached_key(|(key, _)| key.to_string_lossy().to_uppercase());
    environment
}

#[cfg(windows)]
mod native {
    use super::*;
    use std::{
        mem::{size_of, zeroed},
        os::windows::ffi::OsStrExt,
        ptr::{null, null_mut},
    };
    use windows_sys::Win32::{
        Foundation::{CloseHandle, GetLastError, HANDLE, WAIT_TIMEOUT},
        System::{JobObjects::*, Threading::*},
    };

    #[link(name = "kernel32")]
    extern "system" {
        fn GetConsoleWindow() -> *mut core::ffi::c_void;
        fn GenerateConsoleCtrlEvent(dwCtrlEvent: u32, dwProcessGroupId: u32) -> i32;
    }
    const CTRL_C_EVENT: u32 = 0;
    const CTRL_BREAK_EVENT: u32 = 1;

    pub struct Process {
        process: isize,
        job: isize,
        pid: u32,
        started: std::time::Instant,
        graceful_console: bool,
        graceful_exit: bool,
    }
    /// Capture before cleanup/logging makes any other Win32 calls. Never include
    /// imported configuration, command arguments or inherited environment.
    fn failure(stage: &'static str) -> ConnectionError {
        let code = unsafe { GetLastError() };
        crate::diagnostics::event(
            "error",
            "process",
            "windows_api_failed",
            serde_json::json!({"stage":stage,"win32_error":code}),
        );
        ConnectionError::Process
    }
    impl Process {
        pub fn spawn(exe: &Path, args: &[&str], cwd: &Path) -> Result<Self> {
            Self::spawn_internal(exe, args, cwd, false)
        }
        pub fn spawn_console(exe: &Path, args: &[&str], cwd: &Path) -> Result<Self> {
            Self::spawn_internal(exe, args, cwd, true)
        }
        fn spawn_internal(
            exe: &Path,
            args: &[&str],
            cwd: &Path,
            graceful_console: bool,
        ) -> Result<Self> {
            let wide = |s: &std::ffi::OsStr| s.encode_wide().chain(Some(0)).collect::<Vec<_>>();
            let clean_exe = clean_windows_path(exe);
            let clean_cwd = clean_windows_path(cwd);
            let application = wide(&clean_exe);
            let text = std::iter::once(clean_exe.to_string_lossy().into_owned())
                .chain(
                    args.iter()
                        .map(|s| s.strip_prefix(r"\\?\").unwrap_or(s).to_string()),
                )
                .map(|s| quote(&s))
                .collect::<Vec<_>>()
                .join(" ");
            let mut command = wide(std::ffi::OsStr::new(&text));
            let directory = wide(&clean_cwd);
            let mut environment = Vec::new();
            for (key, value) in asset_environment(std::env::vars_os(), cwd) {
                environment.extend(key.encode_wide());
                environment.push(b'=' as u16);
                environment.extend(value.encode_wide());
                environment.push(0);
            }
            environment.push(0);
            let pipes = ChildStdio::new()?;
            unsafe {
                let job = CreateJobObjectW(null(), null());
                if job.is_null() {
                    return Err(failure("CreateJobObjectW"));
                }
                let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = zeroed();
                limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
                if SetInformationJobObject(
                    job,
                    JobObjectExtendedLimitInformation,
                    (&limits as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
                    size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
                ) == 0
                {
                    let error = failure("SetInformationJobObject");
                    CloseHandle(job);
                    return Err(error);
                }
                let has_console = graceful_console && !GetConsoleWindow().is_null();
                let mut startup: STARTUPINFOEXW = zeroed();
                startup.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
                startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES | STARTF_USESHOWWINDOW;
                startup.StartupInfo.wShowWindow = 0; // SW_HIDE
                startup.StartupInfo.hStdInput = pipes.input.handle();
                startup.StartupInfo.hStdOutput = pipes.write.handle();
                startup.StartupInfo.hStdError = pipes.write.handle();
                startup.lpAttributeList = pipes.attributes.pointer();
                let mut child: PROCESS_INFORMATION = zeroed();
                let creation_flags = CREATE_SUSPENDED
                    | CREATE_NEW_PROCESS_GROUP
                    | EXTENDED_STARTUPINFO_PRESENT
                    | CREATE_UNICODE_ENVIRONMENT
                    | if has_console { 0 } else { CREATE_NO_WINDOW };
                if CreateProcessW(
                    application.as_ptr(),
                    command.as_mut_ptr(),
                    null(),
                    null(),
                    1,
                    creation_flags,
                    environment.as_ptr().cast(),
                    directory.as_ptr(),
                    &startup.StartupInfo,
                    &mut child,
                ) == 0
                {
                    let error = failure("CreateProcessW");
                    CloseHandle(job);
                    return Err(error);
                }
                let assignment_error = if AssignProcessToJobObject(job, child.hProcess) == 0 {
                    Some(failure("AssignProcessToJobObject"))
                } else if ResumeThread(child.hThread) == u32::MAX {
                    Some(failure("ResumeThread"))
                } else {
                    None
                };
                if let Some(error) = assignment_error {
                    TerminateProcess(child.hProcess, 1);
                    WaitForSingleObject(child.hProcess, 5000);
                    CloseHandle(child.hThread);
                    CloseHandle(child.hProcess);
                    CloseHandle(job);
                    return Err(error);
                }
                CloseHandle(child.hThread);
                let pid = child.dwProcessId;
                crate::diagnostics::event(
                    "info",
                    "process",
                    "spawned",
                    serde_json::json!({"core_pid":pid,"engine":exe.file_name().map(|s|s.to_string_lossy()),"job_owned":true}),
                );
                let component = exe
                    .file_name()
                    .map(|s| s.to_string_lossy().into_owned())
                    .unwrap_or_else(|| "core".into());
                crate::diagnostics::capture(pipes.reader(), component, pid);
                Ok(Self {
                    process: child.hProcess as isize,
                    job: job as isize,
                    pid,
                    started: std::time::Instant::now(),
                    graceful_console: has_console,
                    graceful_exit: false,
                })
            }
        }
        pub fn stopped_gracefully(&self) -> bool {
            self.graceful_exit
        }
        pub fn alive(&mut self) -> Result<bool> {
            match unsafe { WaitForSingleObject(self.process as HANDLE, 0) } {
                WAIT_TIMEOUT => Ok(true),
                0 => Ok(false),
                _ => Err(failure("WaitForSingleObject")),
            }
        }
        pub fn exit_code(&mut self) -> Result<Option<u32>> {
            if self.alive()? {
                return Ok(None);
            }
            let mut code = 0;
            if unsafe { GetExitCodeProcess(self.process as HANDLE, &mut code) } == 0 {
                return Err(failure("GetExitCodeProcess"));
            }
            Ok(Some(code))
        }
        pub async fn stop(&mut self) -> Result<()> {
            if !self.alive()? {
                self.graceful_exit = true;
                crate::diagnostics::event(
                    "info",
                    "process",
                    "reaped",
                    serde_json::json!({"core_pid":self.pid,"elapsed_ms":self.started.elapsed().as_millis(),"graceful":true}),
                );
                return Ok(());
            }
            if self.graceful_console {
                // Deliver both CTRL_BREAK_EVENT (process group) and CTRL_C_EVENT
                // (shared hidden broker console where broker ignores Ctrl+C) so
                // sing-box's Go runtime runs WintunCloseAdapter immediately.
                unsafe {
                    let _ = GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, self.pid);
                    let _ = GenerateConsoleCtrlEvent(CTRL_C_EVENT, 0);
                }
                let graceful_deadline = tokio::time::Instant::now() + Duration::from_millis(900);
                while tokio::time::Instant::now() < graceful_deadline {
                    if !self.alive()? {
                        self.graceful_exit = true;
                        crate::diagnostics::event(
                            "info",
                            "process",
                            "reaped",
                            serde_json::json!({"core_pid":self.pid,"elapsed_ms":self.started.elapsed().as_millis(),"graceful":true}),
                        );
                        return Ok(());
                    }
                    tokio::time::sleep(Duration::from_millis(15)).await;
                }
            }
            unsafe {
                TerminateJobObject(self.job as HANDLE, 1);
            }
            let deadline = tokio::time::Instant::now() + Duration::from_secs(8);
            loop {
                if !self.alive()? {
                    crate::diagnostics::event(
                        "info",
                        "process",
                        "reaped",
                        serde_json::json!({"core_pid":self.pid,"elapsed_ms":self.started.elapsed().as_millis()}),
                    );
                    return Ok(());
                }
                if tokio::time::Instant::now() >= deadline {
                    return Err(ConnectionError::Cleanup);
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
        }
        pub async fn wait(&mut self, timeout: Duration) -> Result<bool> {
            let deadline = tokio::time::Instant::now() + timeout;
            loop {
                if !self.alive()? {
                    let mut code = 1;
                    unsafe {
                        GetExitCodeProcess(self.process as HANDLE, &mut code);
                    }
                    crate::diagnostics::event(
                        if code == 0 { "info" } else { "error" },
                        "process",
                        "exited",
                        serde_json::json!({"core_pid":self.pid,"exit_code":code,"elapsed_ms":self.started.elapsed().as_millis()}),
                    );
                    return Ok(code == 0);
                }
                if tokio::time::Instant::now() >= deadline {
                    self.stop().await?;
                    return Err(ConnectionError::Timeout);
                }
                tokio::time::sleep(Duration::from_millis(15)).await;
            }
        }
    }
    impl Drop for Process {
        fn drop(&mut self) {
            unsafe {
                if self.graceful_console {
                    let _ = GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, self.pid);
                    let _ = GenerateConsoleCtrlEvent(CTRL_C_EVENT, 0);
                }
                TerminateJobObject(self.job as HANDLE, 1);
                CloseHandle(self.job as HANDLE);
                CloseHandle(self.process as HANDLE);
            }
        }
    }
    struct Handle(isize);
    impl Handle {
        fn handle(&self) -> HANDLE {
            self.0 as HANDLE
        }
        fn take(self) -> HANDLE {
            let h = self.handle();
            std::mem::forget(self);
            h
        }
    }
    impl Drop for Handle {
        fn drop(&mut self) {
            unsafe {
                CloseHandle(self.handle());
            }
        }
    }
    struct Attributes {
        storage: Vec<usize>,
        initialized: bool,
    }
    impl Attributes {
        fn pointer(&self) -> LPPROC_THREAD_ATTRIBUTE_LIST {
            self.storage.as_ptr().cast_mut().cast()
        }
    }
    impl Drop for Attributes {
        fn drop(&mut self) {
            if self.initialized {
                unsafe {
                    DeleteProcThreadAttributeList(self.pointer());
                }
            }
        }
    }
    struct ChildStdio {
        // Attribute values are borrowed by Windows, not copied. Rust drops
        // fields in declaration order: destroy attributes before their backing
        // array and close inherited handles only after that.
        attributes: Attributes,
        _handles: Box<[HANDLE; 2]>,
        read: Handle,
        write: Handle,
        input: Handle,
    }
    impl ChildStdio {
        fn new() -> Result<Self> {
            use windows_sys::Win32::{
                Foundation::{
                    SetHandleInformation, GENERIC_READ, HANDLE_FLAG_INHERIT, INVALID_HANDLE_VALUE,
                },
                Security::SECURITY_ATTRIBUTES,
                Storage::FileSystem::{
                    CreateFileW, FILE_ATTRIBUTE_NORMAL, FILE_SHARE_READ, FILE_SHARE_WRITE,
                    OPEN_EXISTING,
                },
                System::Pipes::CreatePipe,
            };
            unsafe {
                let sa = SECURITY_ATTRIBUTES {
                    nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
                    lpSecurityDescriptor: null_mut(),
                    bInheritHandle: 1,
                };
                let mut read = null_mut();
                let mut write = null_mut();
                if CreatePipe(&mut read, &mut write, &sa, 0) == 0 {
                    return Err(failure("CreatePipe"));
                }
                let read = Handle(read as isize);
                let write = Handle(write as isize);
                if SetHandleInformation(read.handle(), HANDLE_FLAG_INHERIT, 0) == 0 {
                    return Err(failure("SetHandleInformation"));
                }
                let name = "NUL\0".encode_utf16().collect::<Vec<_>>();
                let input = CreateFileW(
                    name.as_ptr(),
                    GENERIC_READ,
                    FILE_SHARE_READ | FILE_SHARE_WRITE,
                    &sa,
                    OPEN_EXISTING,
                    FILE_ATTRIBUTE_NORMAL,
                    null_mut(),
                );
                if input == INVALID_HANDLE_VALUE {
                    return Err(failure("CreateFileW_NUL"));
                }
                let input = Handle(input as isize);
                let mut size = 0;
                InitializeProcThreadAttributeList(null_mut(), 1, 0, &mut size);
                if size == 0 {
                    return Err(failure("InitializeProcThreadAttributeList_size"));
                }
                // Allocate before attributes so error-path local destruction
                // also destroys the attribute list before its borrowed value.
                let mut handles = Box::new([write.handle(), input.handle()]);
                let mut attributes = Attributes {
                    storage: vec![0usize; size.div_ceil(size_of::<usize>())],
                    initialized: false,
                };
                if InitializeProcThreadAttributeList(attributes.pointer(), 1, 0, &mut size) == 0 {
                    return Err(failure("InitializeProcThreadAttributeList"));
                }
                attributes.initialized = true;
                if UpdateProcThreadAttribute(
                    attributes.pointer(),
                    0,
                    PROC_THREAD_ATTRIBUTE_HANDLE_LIST as usize,
                    handles.as_mut_ptr().cast(),
                    size_of::<[HANDLE; 2]>(),
                    null_mut(),
                    null_mut(),
                ) == 0
                {
                    return Err(failure("UpdateProcThreadAttribute"));
                }
                Ok(Self {
                    attributes,
                    _handles: handles,
                    read,
                    write,
                    input,
                })
            }
        }
        fn reader(self) -> std::fs::File {
            use std::os::windows::io::FromRawHandle;
            unsafe { std::fs::File::from_raw_handle(self.read.take()) }
        }
    }
    fn quote(s: &str) -> String {
        let mut result = String::from("\"");
        let mut slashes = 0;
        for c in s.chars() {
            if c == '\\' {
                slashes += 1;
                continue;
            }
            if c == '"' {
                result.push_str(&"\\".repeat(slashes * 2 + 1));
                result.push('"');
            } else {
                result.push_str(&"\\".repeat(slashes));
                result.push(c);
            }
            slashes = 0;
        }
        result.push_str(&"\\".repeat(slashes * 2));
        result.push('"');
        result
    }
}

#[cfg(all(test, windows))]
mod windows_process_tests {
    use super::*;

    /// Exercises the actual STARTUPINFOEX handle-list lifetime across returning
    /// ChildStdio from its constructor. No VPN core, UAC or network operation.
    #[tokio::test]
    async fn inherited_stdio_survives_constructor_return_and_spawn() {
        let system =
            std::path::PathBuf::from(std::env::var_os("SystemRoot").unwrap()).join("System32");
        // An ordinary native executable avoids cmd.exe's special /C quoting
        // rules; /? prints static help and does not inspect user/network data.
        let mut child = Process::spawn(&system.join("where.exe"), &["/?"], &system).unwrap();
        assert!(child.wait(Duration::from_secs(5)).await.unwrap());
        assert_eq!(child.exit_code().unwrap(), Some(0));
        child.stop().await.unwrap();
    }
}
#[cfg(unix)]
mod native {
    use super::*;
    use std::process::Stdio;
    pub struct Process {
        child: tokio::process::Child,
        group: i32,
    }
    impl Process {
        pub fn spawn(exe: &Path, args: &[&str], cwd: &Path) -> Result<Self> {
            let mut c = tokio::process::Command::new(exe);
            c.args(args)
                .current_dir(cwd)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .kill_on_drop(true);
            c.process_group(0);
            let child = c.spawn().map_err(|_| ConnectionError::Process)?;
            let group = child.id().ok_or(ConnectionError::Process)? as i32;
            Ok(Self { child, group })
        }
        pub fn alive(&mut self) -> Result<bool> {
            Ok(self
                .child
                .try_wait()
                .map_err(|_| ConnectionError::Process)?
                .is_none())
        }
        pub fn exit_code(&mut self) -> Result<Option<u32>> {
            use std::os::unix::process::ExitStatusExt;
            Ok(self
                .child
                .try_wait()
                .map_err(|_| ConnectionError::Process)?
                .map(|status| {
                    status
                        .code()
                        .unwrap_or_else(|| 128 + status.signal().unwrap_or(127))
                        as u32
                }))
        }
        pub async fn stop(&mut self) -> Result<()> {
            unsafe {
                libc::kill(-self.group, libc::SIGKILL);
            }
            let _ = self.child.start_kill();
            tokio::time::timeout(Duration::from_secs(8), self.child.wait())
                .await
                .map_err(|_| ConnectionError::Cleanup)?
                .map_err(|_| ConnectionError::Cleanup)?;
            Ok(())
        }
        pub async fn wait(&mut self, timeout: Duration) -> Result<bool> {
            match tokio::time::timeout(timeout, self.child.wait()).await {
                Ok(v) => Ok(v.map_err(|_| ConnectionError::Process)?.success()),
                Err(_) => {
                    self.stop().await?;
                    Err(ConnectionError::Timeout)
                }
            }
        }
    }
    impl Drop for Process {
        fn drop(&mut self) {
            unsafe {
                libc::kill(-self.group, libc::SIGKILL);
            }
        }
    }
}
pub(crate) use native::Process;

#[cfg(test)]
mod environment_tests {
    use super::*;

    #[test]
    fn assets_override_both_flag_spellings_without_changing_inherited_values() {
        let inherited = vec![
            ("XRAY_LOCATION_ASSET".into(), "missing-uppercase".into()),
            ("xray.location.asset".into(), "missing-dotted".into()),
            ("Xray_Location_Asset".into(), "missing-case-alias".into()),
            ("SystemRoot".into(), "C:\\Windows".into()),
            ("UNRELATED".into(), "value=with=equals".into()),
        ];
        let before = inherited.clone();
        let assets = Path::new("C:\\Клиент iDRUG\\cores");
        let result = asset_environment(inherited.clone(), assets);
        assert_eq!(inherited, before);
        assert_eq!(result.len(), 4);
        for key in ["XRAY_LOCATION_ASSET", "xray.location.asset"] {
            assert_eq!(
                result.iter().find(|(k, _)| k == key).unwrap().1,
                assets.as_os_str()
            );
        }
        assert!(result.contains(&("SystemRoot".into(), "C:\\Windows".into())));
        assert!(result.contains(&("UNRELATED".into(), "value=with=equals".into())));
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    #[tokio::test]
    async fn timeout_terminates_real_child_and_cleanup_is_repeatable() {
        let mut p =
            Process::spawn(Path::new("/bin/sh"), &["-c", "sleep 60"], Path::new("/tmp")).unwrap();
        assert!(p.alive().unwrap());
        assert_eq!(p.exit_code().unwrap(), None);
        assert_eq!(
            p.wait(Duration::from_millis(40)).await.unwrap_err(),
            ConnectionError::Timeout
        );
        assert!(!p.alive().unwrap());
        assert!(p.exit_code().unwrap().is_some());
        p.stop().await.unwrap();
    }
    #[tokio::test]
    async fn nonzero_exit_is_not_success() {
        let mut p =
            Process::spawn(Path::new("/bin/sh"), &["-c", "exit 7"], Path::new("/tmp")).unwrap();
        assert!(!p.wait(Duration::from_secs(2)).await.unwrap());
        assert_eq!(p.exit_code().unwrap(), Some(7));
    }
    #[tokio::test]
    async fn config_exit_code_is_available_after_wait() {
        let mut p =
            Process::spawn(Path::new("/bin/sh"), &["-c", "exit 23"], Path::new("/tmp")).unwrap();
        assert!(!p.wait(Duration::from_secs(2)).await.unwrap());
        assert_eq!(p.exit_code().unwrap(), Some(23));
        assert_eq!(p.exit_code().unwrap(), Some(23));
    }
}
