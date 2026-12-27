//! Owned JSON replies for the Qt and AppKit session adapters.
use super::Session;
use anyhow::{ensure, Result};
use serde_json::{json, Value};
use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};

#[no_mangle]
pub extern "C" fn coset_session_create() -> *mut Session {
    Box::into_raw(Box::new(Session::default()))
}

/// # Safety
/// Unique handle from coset_session_create, destroyed once.
#[no_mangle]
pub unsafe extern "C" fn coset_session_destroy(handle: *mut Session) {
    if !handle.is_null() {
        drop(Box::from_raw(handle));
    }
}

/// # Safety
/// The caller owns handle exclusively and passes a NUL-terminated JSON request.
#[no_mangle]
pub unsafe extern "C" fn coset_session_call(
    handle: *mut Session,
    input: *const c_char,
) -> *mut c_char {
    let reply = catch_unwind(AssertUnwindSafe(|| -> Result<Value> {
        ensure!(!input.is_null() && !handle.is_null(), "Invalid session");
        (*handle).handle(&serde_json::from_slice(CStr::from_ptr(input).to_bytes())?)
    }));
    let value = match reply {
        Ok(Ok(reply)) => reply,
        Ok(Err(err)) => {
            json!({"error":format!("{err:#}"), "fatal":handle.as_ref().is_some_and(|s|s.failed)})
        }
        Err(_) => {
            if let Some(handle) = handle.as_mut() {
                handle.failed = true;
            }
            json!({"fatal":true,"error":"Reopen this project. The editor stopped processing edits."})
        }
    };
    CString::new(value.to_string()).unwrap().into_raw()
}

/// # Safety
/// The reply was returned from coset_session_call and is released exactly once.
#[no_mangle]
pub unsafe extern "C" fn coset_session_release(reply: *mut c_char) {
    if !reply.is_null() {
        drop(CString::from_raw(reply));
    }
}

// AppKit keeps its existing editor replica, selection and UndoManager. It
// needs only the same durable queue that the Qt session uses internally.
#[cfg(any(test, target_os = "macos"))]
mod queue {
    use super::*;
    use crate::{field, Journal};
    use std::path::Path;

    /// # Safety
    /// The operation name is a NUL-terminated UTF-8 string.
    #[no_mangle]
    pub unsafe extern "C" fn coset_reviewer_action(op: *const c_char) -> bool {
        !op.is_null()
            && CStr::from_ptr(op)
                .to_str()
                .is_ok_and(crate::reviewer_action)
    }

    #[derive(Default)]
    pub struct Queue(Option<Journal>);

    impl Queue {
        fn apply(&mut self, input: &Value) -> Result<Value> {
            let branch = field(input, "branchID")?;
            if input["op"] == "open" {
                let mut journal = Journal::open(Path::new(field(input, "state")?), branch)?;
                let pending = journal.pending()?;
                self.0 = Some(journal);
                return Ok(json!({"pending":pending}));
            }
            let journal = self
                .0
                .as_mut()
                .ok_or_else(|| anyhow::anyhow!("Open the edit queue first."))?;
            match field(input, "op")? {
                "remember" => journal.remember(branch, input)?,
                "ack" => journal.acknowledge(branch, field(input, "token")?)?,
                _ => anyhow::bail!("Unknown recovery action"),
            }
            Ok(json!({}))
        }
    }

    #[no_mangle]
    pub extern "C" fn coset_queue_create() -> *mut Queue {
        Box::into_raw(Box::new(Queue::default()))
    }

    /// # Safety
    /// Unique handle from coset_queue_create, destroyed once.
    #[no_mangle]
    pub unsafe extern "C" fn coset_queue_destroy(queue: *mut Queue) {
        if !queue.is_null() {
            drop(Box::from_raw(queue));
        }
    }

    /// # Safety
    /// A unique live queue, UTF-8 JSON string, and caller-owned response.
    /// Release the response once with coset_session_release.
    #[no_mangle]
    pub unsafe extern "C" fn coset_queue_call(
        queue: *mut Queue,
        input: *const c_char,
    ) -> *mut c_char {
        let reply = catch_unwind(AssertUnwindSafe(|| -> Result<Value> {
            ensure!(
                !input.is_null() && !queue.is_null(),
                "Invalid recovery queue"
            );
            (*queue).apply(&serde_json::from_slice(CStr::from_ptr(input).to_bytes())?)
        }));
        let value = match reply {
            Ok(Ok(reply)) => reply,
            Ok(Err(err)) => json!({"error":format!("{err:#}")}),
            Err(_) => {
                json!({"error":"Reopen this project. Check the recovery files before continuing."})
            }
        };
        CString::new(value.to_string()).unwrap().into_raw()
    }
}
