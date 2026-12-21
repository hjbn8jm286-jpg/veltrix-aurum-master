//! Thread-safe C ABI FFI for Apple Swift (macOS ARM64, iOS ARM64, iOS Simulator) & cross-platform hosts.
//!
//! Safety invariants:
//! - Every `AurumEngineHandle` wraps a `Mutex<AurumEngine>` for thread-safe concurrent access from Swift actors.
//! - Every returned `char *` is allocated via `CString::into_raw` and MUST be freed via `aurum_string_free`.
//! - Never panics across FFI boundaries (`catch_unwind` + structured JSON error envelope).

use crate::engine::AurumEngine;
use serde_json::{json, Value};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::catch_unwind;
use std::sync::Mutex;

pub struct AurumEngineHandle {
    inner: Mutex<AurumEngine>,
}

fn to_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new(r#"{"ok":false,"error":"interior NUL byte"}"#).unwrap())
        .into_raw()
}

unsafe fn from_c_str(ptr: *const c_char) -> Result<String, &'static str> {
    if ptr.is_null() {
        return Err("null C string pointer");
    }
    CStr::from_ptr(ptr)
        .to_str()
        .map(ToString::to_string)
        .map_err(|_| "invalid UTF-8 in C string")
}

#[no_mangle]
pub extern "C" fn aurum_core_version() -> *mut c_char {
    to_c_string("0.8.0-confluentia".to_string())
}

#[no_mangle]
pub unsafe extern "C" fn aurum_engine_open(
    state_path: *const c_char,
    passphrase: *const c_char,
    display_name: *const c_char,
    device_label: *const c_char,
    err_out: *mut *mut c_char,
) -> *mut AurumEngineHandle {
    let result = catch_unwind(|| -> Result<AurumEngineHandle, String> {
        let sp = from_c_str(state_path).map_err(ToString::to_string)?;
        let pw = from_c_str(passphrase).map_err(ToString::to_string)?;
        let dn = if display_name.is_null() {
            "AURUM User".to_string()
        } else {
            from_c_str(display_name).map_err(ToString::to_string)?
        };
        let dl = if device_label.is_null() {
            "Apple Device".to_string()
        } else {
            from_c_str(device_label).map_err(ToString::to_string)?
        };
        let engine = AurumEngine::open(sp, &pw, &dn, &dl).map_err(|e| format!("{e:#}"))?;
        Ok(AurumEngineHandle {
            inner: Mutex::new(engine),
        })
    });

    match result {
        Ok(Ok(handle)) => Box::into_raw(Box::new(handle)),
        Ok(Err(msg)) => {
            if !err_out.is_null() {
                *err_out = to_c_string(msg);
            }
            std::ptr::null_mut()
        }
        Err(_) => {
            if !err_out.is_null() {
                *err_out = to_c_string("panic inside aurum_engine_open".to_string());
            }
            std::ptr::null_mut()
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn aurum_engine_invoke_json(
    handle: *mut AurumEngineHandle,
    request_json: *const c_char,
) -> *mut c_char {
    let res = catch_unwind(|| -> Value {
        if handle.is_null() {
            return json!({ "ok": false, "error": "null handle" });
        }
        let req_str = match from_c_str(request_json) {
            Ok(s) => s,
            Err(e) => return json!({ "ok": false, "error": e }),
        };
        let req_val: Value = match serde_json::from_str(&req_str) {
            Ok(v) => v,
            Err(e) => return json!({ "ok": false, "error": format!("invalid json: {e}") }),
        };
        let op = req_val.get("op").and_then(|v| v.as_str()).unwrap_or("");
        let args = req_val.get("args").cloned().unwrap_or_else(|| json!({}));

        let h = &*handle;
        let mut guard = match h.inner.lock() {
            Ok(g) => g,
            Err(_) => return json!({ "ok": false, "error": "engine mutex poisoned" }),
        };
        match guard.invoke(op, &args) {
            Ok(data) => json!({ "ok": true, "data": data }),
            Err(e) => json!({ "ok": false, "error": format!("{e:#}") }),
        }
    });

    match res {
        Ok(v) => to_c_string(v.to_string()),
        Err(_) => to_c_string(r#"{"ok":false,"error":"panic inside aurum_engine_invoke_json"}"#.to_string()),
    }
}

#[no_mangle]
pub unsafe extern "C" fn aurum_engine_close(handle: *mut AurumEngineHandle) {
    if !handle.is_null() {
        let _ = Box::from_raw(handle);
    }
}

#[no_mangle]
pub unsafe extern "C" fn aurum_string_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}
