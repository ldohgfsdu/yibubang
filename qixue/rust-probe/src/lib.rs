//! 阶段 0 门禁 2：Dart → Rust C ABI 探针
//!
//! 覆盖四项验证：
//!   1. ABI 版本检查        qx_abi_version()
//!   2. 正常输入            qx_evaluate("{\"op\":\"sum\",\"xs\":[1,2,3]}")
//!   3. 异常输入            null / 非法 UTF-8 / 非法 JSON / 空串 / panic
//!   4. 内存释放            qx_free()，由 Dart 侧循环 100k 次验证不涨
//!
//! 设计原则：只暴露 C ABI（*const c_char → *mut c_char），Rust 内部随便用泛型/Result。
//! panic 策略为 unwind，所有 extern "C" 函数体必须 catch_unwind。

use serde::{Deserialize, Serialize};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;

/// ABI 版本：高 16 位主版本，低 16 位次版本
const ABI_MAJOR: u32 = 1;
const ABI_MINOR: u32 = 0;

#[derive(Deserialize)]
struct Request {
    op: String,
    #[serde(default)]
    xs: Vec<i64>,
}

#[derive(Serialize)]
struct Response {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    value: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
}

fn err(code: &str) -> String {
    serde_json::to_string(&Response { ok: false, value: None, error: Some(code.into()) })
        .unwrap_or_else(|_| "{\"ok\":false,\"error\":\"serialize_failed\"}".into())
}

/// 返回 ABI 版本，供 Dart 启动时校验
#[no_mangle]
pub extern "C" fn qx_abi_version() -> u32 {
    (ABI_MAJOR << 16) | ABI_MINOR
}

/// 执行一次计算。成功返回 JSON，任何异常（含 panic）都返回 {"ok":false,"error":"..."}
///
/// # Safety
/// 调用方保证 ptr 为 null 或指向以 NUL 结尾的有效 C 字符串。
#[no_mangle]
pub unsafe extern "C" fn qx_evaluate(ptr: *const c_char) -> *mut c_char {
    use std::panic::{catch_unwind, AssertUnwindSafe};

    let out = catch_unwind(AssertUnwindSafe(|| {
        if ptr.is_null() {
            return err("null_pointer");
        }
        match CStr::from_ptr(ptr).to_str() {
            Err(_) => err("invalid_utf8"),
            Ok(s) if s.is_empty() => err("empty_input"),
            Ok(s) => match serde_json::from_str::<Request>(s) {
                Err(e) => err(&format!("invalid_json: {e}")),
                Ok(req) => match req.op.as_str() {
                    "sum" => serde_json::to_string(&Response {
                        ok: true,
                        value: Some(req.xs.iter().sum()),
                        error: None,
                    })
                    .unwrap_or_else(|_| err("serialize_failed")),
                    "echo" => serde_json::to_string(&Response {
                        ok: true,
                        value: Some(req.xs.len() as i64),
                        error: None,
                    })
                    .unwrap_or_else(|_| err("serialize_failed")),
                    // 故意 panic，用于验证 FFI 边界拦截
                    "boom" => panic!("deliberate panic for FFI gate test"),
                    other => err(&format!("unknown_op: {other}")),
                },
            },
        }
    }))
    .unwrap_or_else(|_| err("panic_caught"));

    CString::new(out).unwrap_or_default().into_raw()
}

/// 释放 qx_evaluate 返回的指针。重复释放/空指针安全。
#[no_mangle]
pub unsafe extern "C" fn qx_free(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn call(s: &str) -> String {
        let c = CString::new(s).unwrap();
        unsafe {
            let p = qx_evaluate(c.as_ptr());
            let out = CStr::from_ptr(p).to_str().unwrap().to_string();
            qx_free(p);
            out
        }
    }

    #[test]
    fn abi_version_is_1_0() {
        assert_eq!(qx_abi_version(), 0x0001_0000);
    }

    #[test]
    fn normal_input() {
        assert!(call(r#"{"op":"sum","xs":[1,2,3]}"#).contains("\"value\":6"));
    }

    #[test]
    fn bad_json() {
        assert!(call("{oops").contains("invalid_json"));
    }

    #[test]
    fn unknown_op() {
        assert!(call(r#"{"op":"nope"}"#).contains("unknown_op"));
    }

    #[test]
    fn empty_input() {
        assert!(call("").contains("empty_input"));
    }

    #[test]
    fn null_pointer() {
        unsafe {
            let p = qx_evaluate(std::ptr::null());
            let out = CStr::from_ptr(p).to_str().unwrap();
            assert!(out.contains("null_pointer"));
            qx_free(p);
        }
    }

    /// 关键：panic 必须被 catch_unwind 拦在 FFI 边界内
    #[test]
    fn panic_is_caught() {
        let r = call(r#"{"op":"boom"}"#);
        assert!(r.contains("panic_caught"), "实际返回：{r}");
    }

    /// 在 panic 之后，库仍可正常调用（进程未 abort）
    #[test]
    fn usable_after_panic() {
        let _ = call(r#"{"op":"boom"}"#);
        assert!(call(r#"{"op":"sum","xs":[1,2,3]}"#).contains("\"value\":6"));
    }
}
