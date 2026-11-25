use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use crate::account_backup::{
    ExportAccountParams, export_account, import_account, inspect_account_file,
};
use crate::auth::{
    ensure_crypto_provider, poll_login, runtime, start_login, submit_2fa,
};
use crate::device::{check_device_connection, import_pairing_file, sync_expirations_from_device};
use crate::ipa::inspect_ipa;
use crate::models::{CoreError, FfiEnvelope};
use crate::signer::{
    SignInstallParams, get_progress, install_or_refresh_ipa, refresh_all_expiring, sync_self_app,
};
use crate::storage::StorageLayout;

fn cstr_to_string(ptr: *const c_char) -> Result<String, CoreError> {
    if ptr.is_null() {
        return Err(CoreError::new("Null pointer passed to FFI"));
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map(ToString::to_string)
        .map_err(|e| CoreError::new(format!("Invalid UTF-8 string: {e}")))
}

fn into_c_string<T: Serialize>(envelope: FfiEnvelope<T>) -> *mut c_char {
    let json = serde_json::to_string(&envelope).unwrap_or_else(|e| {
        format!(
            r#"{{"ok":false,"data":null,"error":"JSON serialize failed: {}","errorCode":"SERIALIZE_ERROR"}}"#,
            e
        )
    });
    match CString::new(json) {
        Ok(c) => c.into_raw(),
        Err(_) => CString::new(r#"{"ok":false,"data":null,"error":"Interior NUL in JSON","errorCode":"NUL_ERROR"}"#)
            .unwrap()
            .into_raw(),
    }
}

fn ffi_guard<T: Serialize, F: FnOnce() -> Result<T, CoreError>>(f: F) -> *mut c_char {
    let res = catch_unwind(AssertUnwindSafe(f));
    match res {
        Ok(Ok(data)) => into_c_string(FfiEnvelope::success(data)),
        Ok(Err(err)) => into_c_string(FfiEnvelope::<T>::failure(err.message, err.code)),
        Err(_) => into_c_string(FfiEnvelope::<T>::failure(
            "Internal Rust panic caught at FFI boundary",
            Some("RUST_PANIC"),
        )),
    }
}

fn parse_req<T: for<'de> Deserialize<'de>>(req_json: *const c_char) -> Result<T, CoreError> {
    let s = cstr_to_string(req_json)?;
    serde_json::from_str(&s)
        .map_err(|e| CoreError::new(format!("Lỗi JSON đầu vào: {e}")))
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RemoveAppReq {
    data_dir: String,
    app_id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SetAutoRefreshReq {
    data_dir: String,
    app_id: String,
    enabled: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ImportPairingReq {
    data_dir: String,
    source_path: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DeviceReq {
    data_dir: String,
    vpn_ip: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AuthStartReq {
    data_dir: String,
    email: String,
    password: String,
    anisette_url: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AuthSubmit2faReq {
    action: String,
    code: Option<String>,
    phone_id: Option<u32>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct InstallIpaReq {
    data_dir: String,
    ipa_path: String,
    email: String,
    spd_base64: String,
    #[serde(default)]
    password: Option<String>,
    vpn_ip: String,
    anisette_url: String,
    reuse_main_extensions: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RefreshAppReq {
    data_dir: String,
    app_id: String,
    email: String,
    spd_base64: String,
    #[serde(default)]
    password: Option<String>,
    vpn_ip: String,
    anisette_url: String,
    reuse_main_extensions: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct RefreshAllReq {
    data_dir: String,
    email: String,
    spd_base64: String,
    #[serde(default)]
    password: Option<String>,
    vpn_ip: String,
    anisette_url: String,
    threshold_days: u32,
    force_all: bool,
    reuse_main_extensions: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct SyncSelfAppReq {
    data_dir: String,
    bundle_path: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ExportAccountReq {
    data_dir: String,
    email: String,
    first_name: String,
    last_name: String,
    team_id: String,
    team_name: String,
    account_label: Option<String>,
    spd_base64: String,
    #[serde(default)]
    password: Option<String>,
    anisette_url: String,
    passphrase: Option<String>,
    include_pairing: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ImportAccountReq {
    data_dir: String,
    file_path: String,
    passphrase: Option<String>,
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_init() -> *mut c_char {
    ffi_guard(|| {
        ensure_crypto_provider();
        let _ = runtime();
        Ok("ready".to_string())
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        unsafe {
            let _ = CString::from_raw(ptr);
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_get_progress() -> *mut c_char {
    ffi_guard(|| Ok(get_progress()))
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_list_apps(data_dir: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let dir = cstr_to_string(data_dir)?;
        let layout = StorageLayout::new(dir).map_err(CoreError::new)?;
        layout.load_apps().map_err(CoreError::new)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_remove_app(req_json: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let req: RemoveAppReq = parse_req(req_json)?;
        let layout = StorageLayout::new(&req.data_dir).map_err(CoreError::new)?;
        layout.remove_app(&req.app_id).map_err(CoreError::new)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_set_auto_refresh(req_json: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let req: SetAutoRefreshReq = parse_req(req_json)?;
        let layout = StorageLayout::new(&req.data_dir).map_err(CoreError::new)?;
        layout
            .set_auto_refresh(&req.app_id, req.enabled)
            .map_err(CoreError::new)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_inspect_ipa(ipa_path: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let path = cstr_to_string(ipa_path)?;
        inspect_ipa(&PathBuf::from(path)).map_err(CoreError::new)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_import_pairing(req_json: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let req: ImportPairingReq = parse_req(req_json)?;
        import_pairing_file(&PathBuf::from(req.source_path), &PathBuf::from(req.data_dir))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_check_device(req_json: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let req: DeviceReq = parse_req(req_json)?;
        Ok(runtime().block_on(check_device_connection(
            &PathBuf::from(req.data_dir),
            &req.vpn_ip,
        )))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_sync_expirations(req_json: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let req: DeviceReq = parse_req(req_json)?;
        runtime().block_on(sync_expirations_from_device(
            &PathBuf::from(req.data_dir),
            &req.vpn_ip,
        ))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_auth_start(req_json: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let req: AuthStartReq = parse_req(req_json)?;
        start_login(
            req.email,
            req.password,
            PathBuf::from(req.data_dir),
            req.anisette_url,
        )?;
        Ok(true)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_auth_poll() -> *mut c_char {
    ffi_guard(|| Ok(poll_login()))
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_auth_submit_2fa(req_json: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let req: AuthSubmit2faReq = parse_req(req_json)?;
        submit_2fa(&req.action, req.code, req.phone_id)?;
        Ok(true)
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_install_ipa(req_json: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let req: InstallIpaReq = parse_req(req_json)?;
        let params = SignInstallParams {
            data_dir: PathBuf::from(req.data_dir),
            ipa_source_path: PathBuf::from(req.ipa_path),
            existing_app_id: None,
            email: req.email,
            spd_base64: req.spd_base64,
            password: req.password,
            vpn_ip: req.vpn_ip,
            anisette_url: req.anisette_url,
            reuse_main_extensions: req.reuse_main_extensions,
        };
        runtime().block_on(install_or_refresh_ipa(params, None))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_refresh_app(req_json: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let req: RefreshAppReq = parse_req(req_json)?;
        let layout = StorageLayout::new(&req.data_dir).map_err(CoreError::new)?;
        let apps = layout.load_apps().map_err(CoreError::new)?;
        let app = apps
            .into_iter()
            .find(|a| a.id == req.app_id)
            .ok_or_else(|| CoreError::new("Không tìm thấy ứng dụng cần gia hạn"))?;

        let ipa_path = PathBuf::from(&app.ipa_path);
        if !ipa_path.exists() {
            return Err(CoreError::with_code(
                "IPA_MISSING",
                "Không tìm thấy bản IPA lưu trữ gốc. Hãy cài lại file IPA từ máy.",
            ));
        }

        let params = SignInstallParams {
            data_dir: PathBuf::from(req.data_dir),
            ipa_source_path: ipa_path,
            existing_app_id: Some(req.app_id.clone()),
            email: req.email,
            spd_base64: req.spd_base64,
            password: req.password,
            vpn_ip: req.vpn_ip,
            anisette_url: req.anisette_url,
            reuse_main_extensions: req.reuse_main_extensions,
        };

        let res = runtime().block_on(install_or_refresh_ipa(params, None));
        if let Err(ref err) = res {
            let _ = layout.set_app_error(&req.app_id, Some(err.message.clone()));
        }
        res
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_refresh_all(req_json: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let req: RefreshAllReq = parse_req(req_json)?;
        runtime().block_on(refresh_all_expiring(
            PathBuf::from(req.data_dir),
            req.email,
            req.spd_base64,
            req.password,
            req.vpn_ip,
            req.anisette_url,
            req.threshold_days,
            req.force_all,
            req.reuse_main_extensions,
        ))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_sync_self_app(req_json: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let req: SyncSelfAppReq = parse_req(req_json)?;
        sync_self_app(&PathBuf::from(req.data_dir), &PathBuf::from(req.bundle_path))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_export_account(req_json: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let req: ExportAccountReq = parse_req(req_json)?;
        export_account(ExportAccountParams {
            data_dir: PathBuf::from(req.data_dir),
            email: req.email,
            first_name: req.first_name,
            last_name: req.last_name,
            team_id: req.team_id,
            team_name: req.team_name,
            account_label: req.account_label,
            spd_base64: req.spd_base64,
            password: req.password,
            anisette_url: req.anisette_url,
            passphrase: req.passphrase,
            include_pairing: req.include_pairing,
        })
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_inspect_account_file(file_path: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let path = cstr_to_string(file_path)?;
        inspect_account_file(&PathBuf::from(path))
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn autosign_import_account(req_json: *const c_char) -> *mut c_char {
    ffi_guard(|| {
        let req: ImportAccountReq = parse_req(req_json)?;
        import_account(
            &PathBuf::from(req.data_dir),
            &PathBuf::from(req.file_path),
            req.passphrase.as_deref(),
        )
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ffi_init_list_progress_roundtrip() {
        let ptr = autosign_init();
        let json = unsafe { CStr::from_ptr(ptr) }.to_str().unwrap().to_string();
        autosign_free_string(ptr);
        assert!(json.contains(r#""ok":true"#));

        let temp_dir = std::env::temp_dir().join(format!("ffi_test_{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&temp_dir).unwrap();
        let c_dir = CString::new(temp_dir.to_string_lossy().as_ref()).unwrap();

        let list_ptr = autosign_list_apps(c_dir.as_ptr());
        let list_json = unsafe { CStr::from_ptr(list_ptr) }.to_str().unwrap().to_string();
        autosign_free_string(list_ptr);
        assert!(list_json.contains(r#""ok":true"#));
        assert!(list_json.contains(r#""data":[]"#));

        let prog_ptr = autosign_get_progress();
        let prog_json = unsafe { CStr::from_ptr(prog_ptr) }.to_str().unwrap().to_string();
        autosign_free_string(prog_ptr);
        assert!(prog_json.contains(r#""active":false"#));

        std::fs::remove_dir_all(&temp_dir).unwrap();
    }
}
