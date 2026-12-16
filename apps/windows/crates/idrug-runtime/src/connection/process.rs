//! OS-owned process trees: suspended assignment on Windows, process groups on Unix.
use super::{ConnectionError, Result};
use std::{path::Path, time::Duration};

#[cfg(windows)]
mod native {
    use super::*;
    use std::{
        mem::{size_of, zeroed},
        os::windows::ffi::OsStrExt,
        ptr::{null, null_mut},
    };
    use windows_sys::Win32::{
        Foundation::{CloseHandle, HANDLE, WAIT_TIMEOUT},
        System::{JobObjects::*, Threading::*},
    };
    fn startup_error(stage: &'static str) -> ConnectionError {
        let code = std::io::Error::last_os_error()
            .raw_os_error()
            .unwrap_or_default();
        ConnectionError::WindowsStartup(stage, code)
    }
    // Child processes only need Windows and its system binaries. Do not copy
    // account secrets, proxy overrides or XRAY_LOCATION_* from the GUI or the
    // elevated broker. Get directories from Win32, not inherited variables.
    fn core_environment() -> Result<Vec<u16>> {
        use windows_sys::Win32::System::SystemInformation::{
            GetSystemDirectoryW, GetSystemWindowsDirectoryW,
        };
        let mut root = [0_u16; 512];
        let mut system = [0_u16; 512];
        let n =
            unsafe { GetSystemWindowsDirectoryW(root.as_mut_ptr(), root.len() as u32) } as usize;
        if n == 0 || n >= root.len() {
            return Err(startup_error("GetSystemWindowsDirectoryW"));
        }
        let m = unsafe { GetSystemDirectoryW(system.as_mut_ptr(), system.len() as u32) } as usize;
        if m == 0 || m >= system.len() {
            return Err(startup_error("GetSystemDirectoryW"));
        }
        let mut env = Vec::new();
        // Win32 expects a case-insensitively sorted UTF-16 block, with two
        // terminating NUL characters after the last entry.
        for (key, value) in [
            ("PATH=", &system[..m]),
            ("SystemRoot=", &root[..n]),
            ("WINDIR=", &root[..n]),
        ] {
            env.extend(key.encode_utf16());
            env.extend_from_slice(value);
            env.push(0);
        }
        env.push(0);
        Ok(env)
    }

    #[test]
    fn child_environment_has_only_system_paths() {
        let block = core_environment().unwrap();
        assert!(block.ends_with(&[0, 0]));
        let strings = String::from_utf16(&block[..block.len() - 2]).unwrap();
        let pairs = strings
            .split('\0')
            .map(|s| s.split_once('=').unwrap())
            .collect::<Vec<_>>();
        assert_eq!(
            pairs.iter().map(|(key, _)| *key).collect::<Vec<_>>(),
            ["PATH", "SystemRoot", "WINDIR"]
        );
        assert!(pairs.iter().all(|(_, v)| Path::new(v).is_absolute()));
        assert_eq!(pairs[1].1, pairs[2].1);
        assert!(Path::new(pairs[0].1).join("kernel32.dll").is_file());
    }

    pub struct Process {
        process: isize,
        job: isize,
        tun_signal: std::sync::Arc<std::sync::atomic::AtomicU8>,
        pid: u32,
        started: std::time::Instant,
    }
    impl Process {
        pub fn spawn(exe: &Path, args: &[&str], cwd: &Path) -> Result<Self> {
            let wide = |s: &std::ffi::OsStr| s.encode_wide().chain(Some(0)).collect::<Vec<_>>();
            let application = wide(exe.as_os_str());
            let text = std::iter::once(exe.to_string_lossy().into_owned())
                .chain(args.iter().map(|s| s.to_string()))
                .map(|s| quote(&s))
                .collect::<Vec<_>>()
                .join(" ");
            let mut command = wide(std::ffi::OsStr::new(&text));
            let directory = wide(cwd.as_os_str());
            let environment = core_environment()?;
            let pipes = ChildStdio::new()?;
            unsafe {
                let job = CreateJobObjectW(null(), null());
                if job.is_null() {
                    return Err(startup_error("CreateJobObjectW"));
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
                    let error = startup_error("SetInformationJobObject");
                    CloseHandle(job);
                    return Err(error);
                }
                let mut startup: STARTUPINFOEXW = zeroed();
                startup.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
                startup.StartupInfo.dwFlags = STARTF_USESTDHANDLES;
                startup.StartupInfo.hStdInput = pipes.input.handle();
                startup.StartupInfo.hStdOutput = pipes.write.handle();
                startup.StartupInfo.hStdError = pipes.write.handle();
                startup.lpAttributeList = pipes.attributes.pointer();
                let mut child: PROCESS_INFORMATION = zeroed();
                if CreateProcessW(
                    application.as_ptr(),
                    command.as_mut_ptr(),
                    null(),
                    null(),
                    1,
                    CREATE_SUSPENDED
                        | CREATE_NO_WINDOW
                        | EXTENDED_STARTUPINFO_PRESENT
                        | CREATE_UNICODE_ENVIRONMENT,
                    environment.as_ptr().cast(),
                    directory.as_ptr(),
                    &startup.StartupInfo,
                    &mut child,
                ) == 0
                {
                    let error = startup_error("CreateProcessW");
                    CloseHandle(job);
                    return Err(error);
                }
                if AssignProcessToJobObject(job, child.hProcess) == 0
                    || ResumeThread(child.hThread) == u32::MAX
                {
                    let error = startup_error("AssignProcessToJobObject/ResumeThread");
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
                let tun_signal = std::sync::Arc::new(std::sync::atomic::AtomicU8::new(0));
                crate::diagnostics::capture(pipes.reader(), component, pid, tun_signal.clone());
                Ok(Self {
                    process: child.hProcess as isize,
                    job: job as isize,
                    tun_signal,
                    pid,
                    started: std::time::Instant::now(),
                })
            }
        }
        /// The profile worker starts Xray inside a nested job. Never supply
        /// credentials to a listener outside the job created for this launch.
        pub fn owns_child(&self, pid: u32) -> bool {
            if pid == 0 || pid == self.pid {
                return false;
            }
            unsafe {
                let child = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
                if child.is_null() {
                    return false;
                }
                let mut inside = 0;
                let ok = IsProcessInJob(child, self.job as HANDLE, &mut inside) != 0;
                CloseHandle(child);
                ok && inside != 0
            }
        }
        pub fn rejected_profile(&self) -> bool {
            let mut code = 0;
            unsafe { GetExitCodeProcess(self.process as HANDLE, &mut code) != 0 && code == 23 }
        }
        pub fn tun_signal(&self) -> u8 {
            self.tun_signal.load(std::sync::atomic::Ordering::Relaxed)
        }
        pub fn alive(&mut self) -> Result<bool> {
            match unsafe { WaitForSingleObject(self.process as HANDLE, 0) } {
                WAIT_TIMEOUT => Ok(true),
                0 => Ok(false),
                _ => Err(ConnectionError::Process),
            }
        }
        pub async fn stop(&mut self) -> Result<()> {
            let stop_started = std::time::Instant::now();
            if unsafe { TerminateJobObject(self.job as HANDLE, 1) } == 0 {
                return Err(startup_error("TerminateJobObject"));
            }
            let deadline = tokio::time::Instant::now() + Duration::from_secs(8);
            loop {
                let mut accounting: JOBOBJECT_BASIC_ACCOUNTING_INFORMATION = unsafe { zeroed() };
                if unsafe {
                    QueryInformationJobObject(
                        self.job as HANDLE,
                        JobObjectBasicAccountingInformation,
                        (&mut accounting as *mut JOBOBJECT_BASIC_ACCOUNTING_INFORMATION).cast(),
                        size_of::<JOBOBJECT_BASIC_ACCOUNTING_INFORMATION>() as u32,
                        null_mut(),
                    )
                } == 0
                {
                    return Err(startup_error("QueryInformationJobObject"));
                }
                if accounting.ActiveProcesses == 0 {
                    crate::diagnostics::event(
                        "info",
                        "process",
                        "reaped",
                        serde_json::json!({"core_pid":self.pid,"elapsed_ms":stop_started.elapsed().as_millis(),"lifetime_ms":self.started.elapsed().as_millis()}),
                    );
                    return Ok(());
                }
                if tokio::time::Instant::now() >= deadline {
                    return Err(ConnectionError::Cleanup);
                }
                tokio::time::sleep(Duration::from_millis(25)).await;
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
                tokio::time::sleep(Duration::from_millis(25)).await;
            }
        }
    }
    impl Drop for Process {
        fn drop(&mut self) {
            unsafe {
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
    struct Attributes(Vec<usize>);
    impl Attributes {
        fn pointer(&self) -> LPPROC_THREAD_ATTRIBUTE_LIST {
            self.0.as_ptr().cast_mut().cast()
        }
    }
    impl Drop for Attributes {
        fn drop(&mut self) {
            unsafe {
                DeleteProcThreadAttributeList(self.pointer());
            }
        }
    }
    struct ChildStdio {
        read: Handle,
        write: Handle,
        input: Handle,
        attributes: Attributes,
        // UpdateProcThreadAttribute retains lpValue until the list is deleted.
        _inherited_handles: Box<[HANDLE; 2]>,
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
                    return Err(startup_error("CreatePipe"));
                }
                let read = Handle(read as isize);
                let write = Handle(write as isize);
                if SetHandleInformation(read.handle(), HANDLE_FLAG_INHERIT, 0) == 0 {
                    return Err(startup_error("SetHandleInformation"));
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
                    return Err(startup_error("CreateFileW"));
                }
                let input = Handle(input as isize);
                let mut size = 0;
                InitializeProcThreadAttributeList(null_mut(), 1, 0, &mut size);
                if size == 0 {
                    return Err(startup_error("InitializeProcThreadAttributeList(size)"));
                }
                let attributes = Attributes(vec![0usize; size.div_ceil(size_of::<usize>())]);
                if InitializeProcThreadAttributeList(attributes.pointer(), 1, 0, &mut size) == 0 {
                    return Err(startup_error("InitializeProcThreadAttributeList"));
                }
                let mut handles = Box::new([write.handle(), input.handle()]);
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
                    return Err(startup_error("UpdateProcThreadAttribute"));
                }
                Ok(Self {
                    read,
                    write,
                    input,
                    attributes,
                    _inherited_handles: handles,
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

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    #[tokio::test]
    async fn timeout_terminates_real_child_and_cleanup_is_repeatable() {
        let mut p =
            Process::spawn(Path::new("/bin/sh"), &["-c", "sleep 60"], Path::new("/tmp")).unwrap();
        assert!(p.alive().unwrap());
        assert_eq!(
            p.wait(Duration::from_millis(40)).await.unwrap_err(),
            ConnectionError::Timeout
        );
        assert!(!p.alive().unwrap());
        p.stop().await.unwrap();
    }
    #[tokio::test]
    async fn nonzero_exit_is_not_success() {
        let mut p =
            Process::spawn(Path::new("/bin/sh"), &["-c", "exit 7"], Path::new("/tmp")).unwrap();
        assert!(!p.wait(Duration::from_secs(2)).await.unwrap());
    }
}
