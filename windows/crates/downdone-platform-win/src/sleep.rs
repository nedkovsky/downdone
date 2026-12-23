use crate::util::to_wide_null;
use downdone_core::platform::SleepProtecting;
use std::sync::Mutex;
use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
use windows_sys::Win32::System::Power::{
    PowerClearRequest, PowerCreateRequest, PowerRequestSystemRequired, PowerSetRequest,
    SetSuspendState,
};
use windows_sys::Win32::System::Threading::{
    POWER_REQUEST_CONTEXT_SIMPLE_STRING, REASON_CONTEXT, REASON_CONTEXT_0,
};

#[derive(Default)]
struct State {
    handle: Option<isize>,
    count: usize,
    request_active: bool,
}
impl Drop for State {
    fn drop(&mut self) {
        if let Some(handle) = self.handle {
            let handle = handle as *mut std::ffi::c_void;
            // SAFETY: the state owns this valid handle and tracks its active request.
            unsafe {
                if self.request_active {
                    PowerClearRequest(handle, PowerRequestSystemRequired);
                }
                CloseHandle(handle);
            }
        }
    }
}
#[derive(Default)]
pub struct WindowsSleepProtector {
    state: Mutex<State>,
}
impl WindowsSleepProtector {
    pub fn new() -> Self {
        Self::default()
    }
}
impl SleepProtecting for WindowsSleepProtector {
    fn acquire(&self) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if state.count == 0 {
            if state.handle.is_none() {
                let mut reason = to_wide_null("DownDone active transfer");
                let context = REASON_CONTEXT {
                    Version: 0,
                    Flags: POWER_REQUEST_CONTEXT_SIMPLE_STRING,
                    Reason: REASON_CONTEXT_0 {
                        SimpleReasonString: reason.as_mut_ptr(),
                    },
                };
                // SAFETY: context and its NUL-terminated reason remain live for this call.
                let handle = unsafe { PowerCreateRequest(&context) };
                if !handle.is_null() && handle != INVALID_HANDLE_VALUE {
                    state.handle = Some(handle as isize);
                }
            }
            if let Some(handle) = state.handle.filter(|_| !state.request_active) {
                // SAFETY: the handle is owned by state and is a power request.
                state.request_active =
                    unsafe { PowerSetRequest(handle as *mut _, PowerRequestSystemRequired) != 0 };
            }
        }
        state.count = state.count.saturating_add(1);
    }
    fn release(&self) {
        let mut state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if state.count == 0 {
            return;
        }
        state.count -= 1;
        if let Some(handle) = state
            .handle
            .filter(|_| state.count == 0 && state.request_active)
        {
            // SAFETY: this handle has an active system-required request.
            let cleared =
                unsafe { PowerClearRequest(handle as *mut _, PowerRequestSystemRequired) != 0 };
            state.request_active = !cleared;
        }
    }
    fn is_active(&self) -> bool {
        let state = self.state.lock().unwrap_or_else(|e| e.into_inner());
        state.count > 0 && state.request_active
    }
}

pub fn suspend_system() -> Result<(), String> {
    // SAFETY: SetSuspendState takes three BOOLEAN values (sleep, non-forced, wakeup events enabled).
    let ok = unsafe { SetSuspendState(0, 0, 0) != 0 };
    if ok {
        Ok(())
    } else {
        Err("SetSuspendState failed".to_string())
    }
}
