use async_trait::async_trait;
use downdone_core::platform::{
    PlatformError, ProcessOutputHandler, ProcessResult, ProcessRunning, ProcessStream,
};
use std::{
    collections::HashMap,
    os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle},
    path::Path,
    process::Stdio,
    time::Duration,
};
use tokio::io::{AsyncRead, AsyncReadExt};
use windows_sys::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation,
    SetInformationJobObject, TerminateJobObject, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
    JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};
use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;

#[derive(Debug, Default, Clone, Copy)]
pub struct WindowsProcessRunner;

struct Job(OwnedHandle);
impl Job {
    fn new() -> Result<Self, PlatformError> {
        // SAFETY: null security attributes and name request a private, unnamed job.
        let handle = unsafe { CreateJobObjectW(std::ptr::null(), std::ptr::null()) };
        if handle.is_null() {
            return Err(std::io::Error::last_os_error().into());
        }
        // SAFETY: CreateJobObjectW returned a new, exclusively owned handle.
        let job = Self(unsafe { OwnedHandle::from_raw_handle(handle) });
        // SAFETY: the C struct permits zero for all unused limit fields.
        let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { std::mem::zeroed() };
        limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        // SAFETY: job is valid and limits points to the correctly sized structure.
        if unsafe {
            SetInformationJobObject(
                job.0.as_raw_handle(),
                JobObjectExtendedLimitInformation,
                (&limits as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
                std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
            )
        } == 0
        {
            return Err(std::io::Error::last_os_error().into());
        }
        Ok(job)
    }
    fn assign(&self, child: &tokio::process::Child) -> std::io::Result<()> {
        let handle = child
            .raw_handle()
            .ok_or_else(|| std::io::Error::other("Child process handle unavailable"))?;
        // SAFETY: both handles are live for the duration of the call.
        if unsafe { AssignProcessToJobObject(self.0.as_raw_handle(), handle) } == 0 {
            Err(std::io::Error::last_os_error())
        } else {
            Ok(())
        }
    }
    fn terminate(&self) {
        // SAFETY: this job handle is live and owned by self.
        unsafe {
            TerminateJobObject(self.0.as_raw_handle(), 1);
        }
    }
}
async fn read_output<R: AsyncRead + Unpin>(
    mut reader: R,
    stream: ProcessStream,
    callback: Option<ProcessOutputHandler>,
) -> std::io::Result<Vec<u8>> {
    let mut result = Vec::new();
    let mut chunk = [0u8; 8192];
    loop {
        let count = reader.read(&mut chunk).await?;
        if count == 0 {
            break;
        }
        result.extend_from_slice(&chunk[..count]);
        if let Some(callback) = &callback {
            callback(stream, &chunk[..count]);
        }
    }
    Ok(result)
}
#[async_trait]
impl ProcessRunning for WindowsProcessRunner {
    async fn run(
        &self,
        executable: &Path,
        args: &[String],
        timeout: Duration,
        env: Option<&HashMap<String, String>>,
        on_output: Option<ProcessOutputHandler>,
    ) -> Result<ProcessResult, PlatformError> {
        let job = Job::new()?;
        let mut command = tokio::process::Command::new(executable);
        command
            .args(args)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .creation_flags(CREATE_NO_WINDOW);
        if let Some(env) = env {
            command.envs(env);
        }
        let mut child = command.spawn()?;
        if let Err(error) = job.assign(&child) {
            // A short-lived process can exit before assignment; only accept that case.
            if child.try_wait()?.is_none() {
                return Err(error.into());
            }
        }
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| PlatformError::Other("Missing stdout pipe".into()))?;
        let stderr = child
            .stderr
            .take()
            .ok_or_else(|| PlatformError::Other("Missing stderr pipe".into()))?;
        let out = tokio::spawn(read_output(
            stdout,
            ProcessStream::Stdout,
            on_output.clone(),
        ));
        let err = tokio::spawn(read_output(stderr, ProcessStream::Stderr, on_output));
        let (exit_code, timed_out) = match tokio::time::timeout(timeout, child.wait()).await {
            Ok(status) => (status?.code().unwrap_or(-1), false),
            Err(_) => {
                job.terminate();
                let _ = child.kill().await;
                (-1, true)
            }
        };
        // Closing the job also ends descendants that might still hold a pipe open.
        drop(job);
        let stdout = out
            .await
            .map_err(|e| PlatformError::Other(format!("stdout reader failed: {e}")))??;
        let stderr = err
            .await
            .map_err(|e| PlatformError::Other(format!("stderr reader failed: {e}")))??;
        Ok(ProcessResult {
            exit_code,
            stdout,
            stderr,
            timed_out,
        })
    }
}
