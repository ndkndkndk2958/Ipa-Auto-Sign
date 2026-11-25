use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};

use base64::Engine;
use base64::prelude::BASE64_STANDARD;
use isideload::SideloadError;
use isideload::anisette::remote_v3::{DEFAULT_ANISETTE_V3_URL, RemoteV3AnisetteProvider};
use isideload::auth::apple_account::{
    AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse,
};
use isideload::dev::developer_session::DeveloperSession;
use isideload::dev::teams::TeamsApi;
use isideload::util::fs_storage::FsStorage;
use isideload::util::storage::SideloadingStorage;
use plist::Dictionary;
use rootcause::prelude::*;
use tokio::runtime::Runtime;
use tokio::sync::mpsc;

use crate::account_backup::latest_spd_key;
use crate::models::{
    AuthPollResponse, AuthSessionDto, CoreError, TrustedPhoneDto, TwoFactorPromptDto,
};
use crate::storage::StorageLayout;

static TOKIO_RT: OnceLock<Runtime> = OnceLock::new();
static AUTH_MANAGER: OnceLock<Arc<AuthManager>> = OnceLock::new();

pub fn runtime() -> &'static Runtime {
    TOKIO_RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .worker_threads(4)
            .build()
            .expect("Failed to initialize Tokio runtime")
    })
}

pub fn ensure_crypto_provider() {
    let _ = rustls::crypto::ring::default_provider().install_default();
}

#[derive(Default)]
struct AuthInternalState {
    phase: AuthPhase,
    tx_2fa: Option<mpsc::UnboundedSender<TwoFactorCallbackResponse>>,
}

#[derive(Default, Clone)]
enum AuthPhase {
    #[default]
    Idle,
    Pending,
    Needs2FA(TwoFactorPromptDto),
    Authenticated(AuthSessionDto),
    Failed(String),
}

pub struct AuthManager {
    state: Mutex<AuthInternalState>,
}

impl AuthManager {
    fn global() -> Arc<Self> {
        AUTH_MANAGER
            .get_or_init(|| {
                Arc::new(Self {
                    state: Mutex::new(AuthInternalState::default()),
                })
            })
            .clone()
    }
}

pub fn build_anisette_provider(
    data_dir: &Path,
    anisette_url: &str,
) -> Result<RemoteV3AnisetteProvider, CoreError> {
    let layout = StorageLayout::new(data_dir).map_err(CoreError::new)?;
    let store_dir = layout.isideload_store_dir();
    std::fs::create_dir_all(&store_dir)
        .map_err(|e| CoreError::new(format!("Không thể tạo thư mục Anisette store: {e}")))?;

    let url = if anisette_url.trim().is_empty() {
        DEFAULT_ANISETTE_V3_URL
    } else {
        anisette_url.trim()
    };

    RemoteV3AnisetteProvider::new(url, Box::new(FsStorage::new(store_dir)), "0".to_string())
        .map_err(|e| CoreError::new(format!("Không khởi tạo được Anisette v3 provider: {e}")))
}

pub fn start_login(
    email: String,
    password: String,
    data_dir: PathBuf,
    anisette_url: String,
) -> Result<(), CoreError> {
    ensure_crypto_provider();
    let manager = AuthManager::global();
    let (tx, rx) = mpsc::unbounded_channel::<TwoFactorCallbackResponse>();
    let rx = Arc::new(tokio::sync::Mutex::new(rx));

    {
        let mut guard = manager
            .state
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        guard.phase = AuthPhase::Pending;
        guard.tx_2fa = Some(tx);
    }

    let mgr_clone = manager.clone();
    runtime().spawn(async move {
        let outcome = run_login_flow(
            &email,
            &password,
            &data_dir,
            &anisette_url,
            mgr_clone.clone(),
            rx,
        )
        .await;

        let mut guard = mgr_clone
            .state
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        guard.tx_2fa = None;
        guard.phase = match outcome {
            Ok(session) => AuthPhase::Authenticated(session),
            Err(err) => AuthPhase::Failed(err),
        };
    });

    Ok(())
}

async fn run_login_flow(
    email: &str,
    password: &str,
    data_dir: &Path,
    anisette_url: &str,
    manager: Arc<AuthManager>,
    rx: Arc<tokio::sync::Mutex<mpsc::UnboundedReceiver<TwoFactorCallbackResponse>>>,
) -> Result<AuthSessionDto, String> {
    let provider = build_anisette_provider(data_dir, anisette_url).map_err(|e| e.message)?;

    let mgr_for_cb = manager.clone();
    let rx_for_cb = rx.clone();

    let mut account = AppleAccount::builder(email)
        .anisette_provider(provider)
        .login(password, move |params: TwoFactorCallbackParams| {
            let mgr = mgr_for_cb.clone();
            let rx = rx_for_cb.clone();
            async move {
                let prompt = TwoFactorPromptDto {
                    unknown: params.unknown,
                    sms: params.sms,
                    last_error: params.last_error,
                    selected_number_id: params.selected_number_id,
                    numbers: params
                        .numbers
                        .into_iter()
                        .map(|n| TrustedPhoneDto {
                            id: n.id,
                            number_with_dial_code: n.number_with_dial_code,
                            last_two_digits: n.last_two_digits,
                            push_mode: n.push_mode,
                        })
                        .collect(),
                };
                {
                    let mut guard = mgr.state.lock().unwrap_or_else(|p| p.into_inner());
                    guard.phase = AuthPhase::Needs2FA(prompt);
                }

                let mut rx_guard = rx.lock().await;
                let response = rx_guard
                    .recv()
                    .await
                    .unwrap_or(TwoFactorCallbackResponse::Abort);

                {
                    let mut guard = mgr.state.lock().unwrap_or_else(|p| p.into_inner());
                    guard.phase = AuthPhase::Pending;
                }
                Ok(response)
            }
        })
        .await
        .map_err(|e| format!("Đăng nhập Apple ID thất bại: {e}"))?;

    let spd_dict = account
        .spd
        .as_ref()
        .ok_or_else(|| "Apple ID không trả về phiên đăng nhập (SPD)".to_string())?;
    let spd_buf = cache_spd_dict(data_dir, email, spd_dict)?;
    let spd_base64 = BASE64_STANDARD.encode(spd_buf);

    let (first_name, last_name) = account.get_name().unwrap_or_default();

    let mut dev_session = DeveloperSession::from_account(&mut account)
        .await
        .map_err(|e| format!("Không lấy được Developer Session: {e}"))?;
    let teams = dev_session
        .list_teams()
        .await
        .map_err(|e| format!("Không lấy được danh sách Apple Developer Team: {e}"))?;
    let team = teams
        .into_iter()
        .next()
        .ok_or_else(|| "Tài khoản Apple ID này chưa có Developer Team".to_string())?;

    Ok(AuthSessionDto {
        email: email.to_string(),
        first_name,
        last_name,
        team_id: team.team_id,
        team_name: team.name.unwrap_or_else(|| "Personal Team".to_string()),
        spd_base64,
        password: None,
    })
}

pub fn poll_login() -> AuthPollResponse {
    let manager = AuthManager::global();
    let guard = manager.state.lock().unwrap_or_else(|p| p.into_inner());
    match &guard.phase {
        AuthPhase::Idle => AuthPollResponse {
            state: "idle".to_string(),
            two_factor: None,
            session: None,
            error: None,
        },
        AuthPhase::Pending => AuthPollResponse {
            state: "pending".to_string(),
            two_factor: None,
            session: None,
            error: None,
        },
        AuthPhase::Needs2FA(prompt) => AuthPollResponse {
            state: "needs_2fa".to_string(),
            two_factor: Some(prompt.clone()),
            session: None,
            error: None,
        },
        AuthPhase::Authenticated(session) => AuthPollResponse {
            state: "authenticated".to_string(),
            two_factor: None,
            session: Some(session.clone()),
            error: None,
        },
        AuthPhase::Failed(err) => AuthPollResponse {
            state: "failed".to_string(),
            two_factor: None,
            session: None,
            error: Some(err.clone()),
        },
    }
}

pub fn submit_2fa(
    action: &str,
    code: Option<String>,
    phone_id: Option<u32>,
) -> Result<(), CoreError> {
    let response = match action {
        "submit_code" => TwoFactorCallbackResponse::SubmitCode(
            code.ok_or_else(|| CoreError::new("Thiếu mã xác thực 2FA"))?,
        ),
        "send_sms" => TwoFactorCallbackResponse::SendSms(
            phone_id.ok_or_else(|| CoreError::new("Thiếu ID số điện thoại nhận SMS"))?,
        ),
        "send_to_devices" => TwoFactorCallbackResponse::SendToDevices,
        "resend" => TwoFactorCallbackResponse::ResendCode,
        "abort" => TwoFactorCallbackResponse::Abort,
        other => {
            return Err(CoreError::new(format!("Hành động 2FA không hợp lệ: {other}")));
        }
    };

    let manager = AuthManager::global();
    let guard = manager.state.lock().unwrap_or_else(|p| p.into_inner());
    let tx = guard.tx_2fa.as_ref().ok_or_else(|| {
        CoreError::new("Không có phiên chờ xác thực 2FA nào đang hoạt động")
    })?;
    tx.send(response)
        .map_err(|_| CoreError::new("Không thể gửi mã 2FA tới tiến trình đăng nhập"))
}

fn cache_spd_dict(data_dir: &Path, email: &str, spd_dict: &Dictionary) -> Result<Vec<u8>, String> {
    let mut spd_buf = Vec::new();
    plist::to_writer_binary(&mut spd_buf, spd_dict)
        .map_err(|e| format!("Không thể mã hoá phiên Apple ID: {e}"))?;
    save_spd_bytes(data_dir, email, &spd_buf);
    Ok(spd_buf)
}

fn save_spd_bytes(data_dir: &Path, email: &str, spd_bytes: &[u8]) {
    if let Ok(layout) = StorageLayout::new(data_dir) {
        let store_dir = layout.isideload_store_dir();
        if std::fs::create_dir_all(&store_dir).is_ok() {
            let store = FsStorage::new(store_dir);
            let _ = store.store_data(&latest_spd_key(email), spd_bytes);
        }
    }
}

fn is_apple_auth_rejection(report: &Report) -> bool {
    let has_auth_err = report.iter_reports().any(|node| {
        node.downcast_current_context::<SideloadError>()
            .is_some_and(|e| matches!(e, SideloadError::AuthWithMessage(_, _)))
    });
    if has_auth_err {
        return true;
    }
    let msg = format!("{report}");
    msg.contains("No 2FA code provided") || msg.contains("SPD not available")
}

/// Restores a `DeveloperSession` from cached `SPD` (preferring freshly refreshed `latest_spd`)
/// and transparently runs silent SRP re-login using the Keychain password + trusted
/// `anisette_state` if Apple reports `-22411` / expired `GsIdmsToken`.
pub async fn restore_developer_session(
    email: &str,
    spd_base64: &str,
    password: Option<&str>,
    data_dir: &Path,
    anisette_url: &str,
) -> Result<DeveloperSession, CoreError> {
    ensure_crypto_provider();

    let mut candidates: Vec<(Vec<u8>, bool)> = Vec::new();
    if let Ok(layout) = StorageLayout::new(data_dir) {
        let store = FsStorage::new(layout.isideload_store_dir());
        if let Ok(Some(cached_bytes)) = store.retrieve_data(&latest_spd_key(email)) {
            if !cached_bytes.is_empty() {
                candidates.push((cached_bytes, true));
            }
        }
    }
    if !spd_base64.trim().is_empty() {
        if let Ok(session_bytes) = BASE64_STANDARD.decode(spd_base64) {
            if !session_bytes.is_empty()
                && !candidates.iter().any(|(existing, _)| existing == &session_bytes)
            {
                candidates.push((session_bytes, false));
            }
        }
    }

    let mut last_err: Option<Report> = None;

    for (spd_bytes, from_cache) in candidates {
        let Ok(spd_dict) = plist::from_bytes::<Dictionary>(&spd_bytes) else {
            continue;
        };
        let provider = build_anisette_provider(data_dir, anisette_url)?;
        match AppleAccount::builder(email).anisette_provider(provider).build().await {
            Ok(mut account) => {
                account.spd = Some(spd_dict);
                match DeveloperSession::from_account(&mut account).await {
                    Ok(session) => {
                        if !from_cache {
                            save_spd_bytes(data_dir, email, &spd_bytes);
                        }
                        return Ok(session);
                    }
                    Err(e) => last_err = Some(e),
                }
            }
            Err(e) => last_err = Some(e),
        }
    }

    if let Some(pw) = password.filter(|p| !p.is_empty()) {
        let provider = build_anisette_provider(data_dir, anisette_url)?;
        match AppleAccount::builder(email)
            .anisette_provider(provider)
            .login(pw, |_| async { Ok(TwoFactorCallbackResponse::Abort) })
            .await
        {
            Ok(mut fresh_account) => {
                if let Some(ref spd_dict) = fresh_account.spd {
                    let _ = cache_spd_dict(data_dir, email, spd_dict);
                }
                match DeveloperSession::from_account(&mut fresh_account).await {
                    Ok(session) => return Ok(session),
                    Err(e) => last_err = Some(e),
                }
            }
            Err(relogin_err) => last_err = Some(relogin_err),
        }
    }

    match last_err {
        Some(err) if is_apple_auth_rejection(&err) => Err(CoreError::with_code(
            "AUTH_EXPIRED",
            format!("Phiên Apple ID đã hết hạn, vui lòng đăng nhập lại: {err}"),
        )),
        Some(err) => Err(CoreError::with_code(
            "NETWORK_ERROR",
            format!("Lỗi kết nối Apple / Anisette (giữ nguyên phiên đăng nhập): {err}"),
        )),
        None => Err(CoreError::with_code(
            "AUTH_EXPIRED",
            "Phiên Apple ID không hợp lệ hoặc bị hỏng, vui lòng đăng nhập lại.",
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classifies_auth_vs_network_errors() {
        let auth_rep: Report = SideloadError::AuthWithMessage(
            -22411,
            "This action cannot be completed at this time".to_string(),
        )
        .into();
        assert!(is_apple_auth_rejection(&auth_rep));

        let twofa_rep = report!("No 2FA code provided, aborting");
        assert!(is_apple_auth_rejection(&twofa_rep));

        let net_rep = report!("Failed to request /v3/client_info from anisette server");
        assert!(!is_apple_auth_rejection(&net_rep));
    }
}
