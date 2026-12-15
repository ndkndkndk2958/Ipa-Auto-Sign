use std::collections::{HashSet, VecDeque};
use std::fs::File;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use idevice::{
    IdeviceService,
    afc::{
        AfcClient,
        opcode::{AfcFopenMode, LinkType},
    },
    installation_proxy::InstallationProxyClient,
    misagent::MisagentClient,
    provider::TcpProvider,
};
use isideload::SideloadError;
use isideload::dev::app_groups::AppGroupsApi;
use isideload::dev::app_ids::{AppIdsApi, Profile};
use isideload::dev::certificates::{CertificatesApi, DevelopmentCertificate};
use isideload::dev::device_type::DeveloperDeviceType;
use isideload::dev::developer_session::DeveloperSession;
use isideload::dev::devices::DevicesApi;
use isideload::dev::teams::{DeveloperTeam, TeamsApi};
use isideload::sideload::application::{Application, SpecialApp};
use isideload::sideload::builder::{ExtensionsBehavior, MaxCertsBehavior};
use isideload::sideload::cert_identity::CertificateIdentity;
use isideload::sideload::sign;
use isideload::util::callbacks::MaxCertsCallbackBox;
use isideload::util::device::IdeviceInfo;
use isideload::util::fs_storage::FsStorage;
use plist::Dictionary;
use uuid::Uuid;

use crate::auth::restore_developer_session;
use crate::device::{build_tcp_provider, format_idevice_error, start_heartbeat};
use crate::ipa::{
    extract_app_name, extract_bundle_id, extract_icon_to_file,
    extract_mobileprovision_entitlements, extract_version, inspect_presigned_ipa_for_device,
    package_app_bundle_to_ipa, parse_mobileprovision, read_app_info_dict,
};
use crate::models::{
    CoreError, InstalledDevIdentity, OperationProgress, ProvisioningProfileInfo, RefreshFailure,
    RefreshSummary, SELF_APP_ID, SelfAppSyncResult, TrackedApp,
};
use crate::storage::StorageLayout;

static PROGRESS: OnceLock<Mutex<OperationProgress>> = OnceLock::new();

fn progress_lock() -> &'static Mutex<OperationProgress> {
    PROGRESS.get_or_init(|| Mutex::new(OperationProgress::default()))
}

fn update_progress(
    active: bool,
    operation: &str,
    target_id: Option<&str>,
    stage: &str,
    progress: f32,
) {
    let mut guard = progress_lock().lock().unwrap_or_else(|p| p.into_inner());
    *guard = OperationProgress {
        active,
        operation: operation.to_string(),
        target_id: target_id.map(ToString::to_string),
        stage: stage.to_string(),
        progress: progress.clamp(0.0, 1.0),
    };
}

pub fn get_progress() -> OperationProgress {
    progress_lock()
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .clone()
}

pub struct SignInstallParams {
    pub data_dir: PathBuf,
    pub ipa_source_path: PathBuf,
    pub existing_app_id: Option<String>,
    pub preferred_bundle_id: Option<String>,
    pub email: String,
    pub spd_base64: String,
    pub password: Option<String>,
    pub vpn_ip: String,
    pub anisette_url: String,
    pub reuse_main_extensions: bool,
}

pub struct RefreshAppParams {
    pub data_dir: PathBuf,
    pub app_id: String,
    pub email: String,
    pub spd_base64: String,
    pub password: Option<String>,
    pub vpn_ip: String,
    pub anisette_url: String,
    pub reuse_main_extensions: bool,
}

fn now_epoch() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

const SIGNING_MACHINE_NAME: &str = "IPA Auto Sign";

fn extract_developer_error(report: &rootcause::Report) -> Option<(i64, String)> {
    report
        .iter_reports()
        .find_map(|node| node.downcast_current_context::<SideloadError>())
        .and_then(|err| match err {
            SideloadError::DeveloperError(code, msg) => Some((*code, msg.clone())),
            _ => None,
        })
}

fn cert_revocation_tier(cert: &DevelopmentCertificate) -> u8 {
    if cert.machine_name.as_deref() == Some(SIGNING_MACHINE_NAME) {
        return 0;
    }
    if cert
        .name
        .as_deref()
        .is_some_and(|n| n.contains("iOS Development") || n.contains("iPhone Developer"))
    {
        return 1;
    }
    // Preserve universal "Apple Development" certs (typically Xcode on Mac) unless all other slots failed.
    2
}

/// Deduplicates team development certs by serial and orders revocation candidates in 3 tiers:
/// stale `IPA Auto Sign` certs -> legacy iOS/iPhone Developer certs -> Xcode universal certs.
fn prioritize_certs_for_revocation(
    certs: Vec<DevelopmentCertificate>,
) -> Vec<DevelopmentCertificate> {
    let mut seen = HashSet::new();
    let mut deduped = Vec::new();

    for cert in certs {
        let Some(serial) = cert.serial_number.as_deref() else {
            continue;
        };
        if seen.insert(serial.to_string()) {
            deduped.push(cert);
        }
    }

    deduped.sort_by_key(cert_revocation_tier);
    deduped
}

/// Revokes a development cert using `DeveloperDeviceType::Any` first because Apple's `ios/`
/// endpoint rejects universal `"Apple Development"` certificates with Developer error `7252`,
/// falling back to `DeveloperDeviceType::Ios` only for legacy iOS-only certificates.
async fn revoke_dev_cert_any_or_ios(
    dev_session: &mut DeveloperSession,
    team: &DeveloperTeam,
    serial: &str,
) -> Result<(), CoreError> {
    match dev_session
        .revoke_development_cert(team, serial, DeveloperDeviceType::Any)
        .await
    {
        Ok(()) => Ok(()),
        Err(any_err) => dev_session
            .revoke_development_cert(team, serial, DeveloperDeviceType::Ios)
            .await
            .map_err(|ios_err| {
                CoreError::new(format!(
                    "Không thể thu hồi chứng chỉ cũ ({serial}): Any={any_err}; iOS={ios_err}"
                ))
            }),
    }
}

async fn retrieve_cert_identity(
    email: &str,
    dev_session: &mut DeveloperSession,
    team: &DeveloperTeam,
    storage: &FsStorage,
) -> Result<CertificateIdentity, CoreError> {
    let err = match CertificateIdentity::retrieve(
        SIGNING_MACHINE_NAME,
        email,
        dev_session,
        team,
        storage,
        &MaxCertsBehavior::<MaxCertsCallbackBox>::Error,
    )
    .await
    {
        Ok(identity) => return Ok(identity),
        Err(err) => err,
    };

    if !matches!(extract_developer_error(&err), Some((7460, _))) {
        return Err(CoreError::new(format!("Lỗi lấy chứng chỉ ký: {err}")));
    }

    // Apple Developer error 7460 means all active development cert slots are full.
    // `isideload`'s built-in revoke fails with 7252 on Xcode universal certs, so we query both
    // Any + iOS endpoints and revoke via `revoke_dev_cert_any_or_ios`.
    let mut combined = dev_session
        .list_all_development_certs(team, DeveloperDeviceType::Any)
        .await
        .unwrap_or_default();
    if let Ok(ios_certs) = dev_session
        .list_all_development_certs(team, DeveloperDeviceType::Ios)
        .await
    {
        combined.extend(ios_certs);
    }

    let candidates = prioritize_certs_for_revocation(combined);
    if candidates.is_empty() {
        return Err(CoreError::new(
            "Đã đạt giới hạn chứng chỉ nhưng không tìm thấy chứng chỉ nào trên Apple Portal để thu hồi.",
        ));
    }

    let mut last_err = format!("{err}");
    for cert in candidates.into_iter().take(4) {
        let Some(serial) = cert.serial_number.as_deref() else {
            continue;
        };
        revoke_dev_cert_any_or_ios(dev_session, team, serial).await?;

        match CertificateIdentity::retrieve(
            SIGNING_MACHINE_NAME,
            email,
            dev_session,
            team,
            storage,
            &MaxCertsBehavior::<MaxCertsCallbackBox>::Error,
        )
        .await
        {
            Ok(identity) => return Ok(identity),
            Err(retry_err) => {
                if matches!(extract_developer_error(&retry_err), Some((7460, _))) {
                    last_err = format!("{retry_err}");
                    continue;
                }
                return Err(CoreError::new(format!(
                    "Lỗi lấy chứng chỉ ký sau khi thu hồi chứng chỉ cũ: {retry_err}"
                )));
            }
        }
    }

    Err(CoreError::new(format!(
        "Không thể cấp chứng chỉ mới sau khi thu hồi chứng chỉ cũ: {last_err}"
    )))
}

#[derive(Debug, PartialEq, Eq)]
enum BundleIdDecision {
    UseDirect(String),
    TryClaimOriginal,
    UseTeamSuffixed(String),
}

/// Decides whether an app can keep its original `CFBundleIdentifier` (for in-place overwrite of
/// Xcode/personal apps on the same team) or must fall back to `<bundle_id>.<team_id>`.
fn decide_target_bundle_id(
    orig_bundle_id: &str,
    team_id: &str,
    owned_ids: &HashSet<&str>,
) -> BundleIdDecision {
    let team_suffix = format!(".{team_id}");
    if orig_bundle_id.ends_with(&team_suffix) || owned_ids.contains(orig_bundle_id) {
        return BundleIdDecision::UseDirect(orig_bundle_id.to_string());
    }

    let suffixed = format!("{orig_bundle_id}.{team_id}");
    if owned_ids.contains(suffixed.as_str()) {
        return BundleIdDecision::UseDirect(suffixed);
    }

    if orig_bundle_id.contains('_') {
        // Apple Developer Portal forbids creating new App IDs that contain underscores.
        return BundleIdDecision::UseTeamSuffixed(suffixed);
    }

    BundleIdDecision::TryClaimOriginal
}

async fn resolve_target_bundle_id(
    dev_session: &mut DeveloperSession,
    team: &DeveloperTeam,
    orig_bundle_id: &str,
    preferred_bundle_id: Option<&str>,
    app_name: &str,
) -> Result<String, CoreError> {
    let listed = dev_session
        .list_app_ids(team, None)
        .await
        .map_err(|e| CoreError::new(format!("Không lấy được danh sách App ID: {e}")))?;

    let owned_ids: HashSet<&str> = listed
        .app_ids
        .iter()
        .map(|id| id.identifier.as_str())
        .collect();

    if let Some(pref) = preferred_bundle_id.filter(|s| !s.is_empty()) {
        let team_suffix = format!(".{}", team.team_id);
        if owned_ids.contains(pref) || pref.ends_with(&team_suffix) {
            return Ok(pref.to_string());
        }
    }

    match decide_target_bundle_id(orig_bundle_id, &team.team_id, &owned_ids) {
        BundleIdDecision::UseDirect(id) => Ok(id),
        BundleIdDecision::UseTeamSuffixed(suffixed) => Ok(suffixed),
        BundleIdDecision::TryClaimOriginal => {
            if listed.available_quantity.is_some_and(|avail| avail <= 0) {
                return Err(CoreError::new(
                    "Tài khoản Apple miễn phí đã hết lượt tạo App ID trong 7 ngày (tối đa 10 App ID).",
                ));
            }

            match dev_session
                .add_app_id(team, app_name, orig_bundle_id, None)
                .await
            {
                Ok(_) => Ok(orig_bundle_id.to_string()),
                Err(err) => {
                    if let Some((code, msg)) = extract_developer_error(&err) {
                        let lower = msg.to_lowercase();
                        let unavailable_globally = matches!(code, 9401 | 9411 | 9412)
                            || lower.contains("not available")
                            || lower.contains("cannot be registered");
                        if unavailable_globally {
                            return Ok(format!("{orig_bundle_id}.{}", team.team_id));
                        }
                    }
                    Err(CoreError::new(format!(
                        "Không thể đăng ký App ID {orig_bundle_id}: {err}"
                    )))
                }
            }
        }
    }
}

async fn sign_ipa_bundle(
    ipa_path: PathBuf,
    data_dir: &Path,
    email: &str,
    dev_session: &mut DeveloperSession,
    team: &DeveloperTeam,
    reuse_main_extensions: bool,
    preferred_bundle_id: Option<&str>,
    device_udid: &str,
    op_name: &str,
    app_id: &str,
) -> Result<PathBuf, CoreError> {
    let layout = StorageLayout::new(data_dir).map_err(CoreError::new)?;
    let store_dir = layout.isideload_store_dir();
    std::fs::create_dir_all(&store_dir)
        .map_err(|e| CoreError::new(format!("Không thể tạo isideload store: {e}")))?;
    let storage = FsStorage::new(store_dir);

    let cert_identity = retrieve_cert_identity(email, dev_session, team, &storage).await?;

    update_progress(
        true,
        op_name,
        Some(app_id),
        "Đang chuẩn bị App ID & Provisioning Profile...",
        0.20 + 0.1 * 0.35,
    );

    let mut app = Application::new(ipa_path)
        .map_err(|e| CoreError::new(format!("Lỗi giải nén IPA để ký: {e}")))?;
    let mut cleanup_on_err = TempBundleCleanup(Some(app.bundle.bundle_dir.clone()));

    let special = app.get_special_app();
    let orig_bundle_id = app
        .main_bundle_id()
        .map_err(|e| CoreError::new(format!("Không đọc được Bundle ID IPA: {e}")))?;
    let main_app_name = app
        .main_app_name()
        .map_err(|e| CoreError::new(format!("Không đọc được tên ứng dụng IPA: {e}")))?;

    let target_bundle_id = resolve_target_bundle_id(
        dev_session,
        team,
        &orig_bundle_id,
        preferred_bundle_id,
        &main_app_name,
    )
    .await?;
    if target_bundle_id != orig_bundle_id {
        app.update_bundle_id(&orig_bundle_id, &target_bundle_id)
            .map_err(|e| CoreError::new(format!("Lỗi cập nhật Bundle ID: {e}")))?;
    }

    let extensions_behavior = if reuse_main_extensions {
        ExtensionsBehavior::ReuseMain
    } else {
        ExtensionsBehavior::RegisterAll
    };

    let mut app_ids = app
        .register_app_ids(&extensions_behavior, dev_session, team)
        .await
        .map_err(|e| CoreError::new(format!("Lỗi đăng ký App ID: {e}")))?;
    let main_app_id = app_ids
        .iter()
        .find(|id| id.identifier == target_bundle_id)
        .cloned()
        .ok_or_else(|| {
            CoreError::new(format!(
                "Không tìm thấy App ID {target_bundle_id} sau khi đăng ký"
            ))
        })?;

    let has_extensions = !app.bundle.app_extensions().is_empty();
    let group_identifier = format!(
        "group.{}",
        if special == Some(SpecialApp::SideStoreLc) {
            format!("com.SideStore.SideStore.{}", team.team_id)
        } else {
            target_bundle_id.clone()
        }
    );

    // Only provision App Groups when the bundle actually contains extensions or special AltStore/SideStore metadata.
    if special.is_some() || has_extensions {
        let app_group = dev_session
            .ensure_app_group(team, &main_app_name, &group_identifier, None)
            .await
            .map_err(|e| CoreError::new(format!("Lỗi tạo App Group: {e}")))?;

        for id in app_ids.iter_mut() {
            id.ensure_group_feature(dev_session, team)
                .await
                .map_err(|e| CoreError::new(format!("Lỗi bật App Group feature: {e}")))?;
            dev_session
                .assign_app_group(team, &app_group, id, None)
                .await
                .map_err(|e| CoreError::new(format!("Lỗi gán App Group: {e}")))?;
        }
    }

    update_progress(
        true,
        op_name,
        Some(app_id),
        "Đang tải Provisioning Profile...",
        0.20 + 0.15 * 0.35,
    );

    app.apply_special_app_behavior(&special, &group_identifier, &cert_identity, None, Some(device_udid))
        .await
        .map_err(|e| CoreError::new(format!("Lỗi xử lý bundle đặc biệt: {e}")))?;

    let main_provisioning_profile = dev_session
        .download_team_provisioning_profile(team, &main_app_id, None)
        .await
        .map_err(|e| CoreError::new(format!("Lỗi tải Provisioning Profile: {e}")))?;

    let mut provisioning_profiles: Vec<(String, Profile, Dictionary)> = Vec::new();
    if has_extensions {
        match extensions_behavior {
            ExtensionsBehavior::ReuseMain => {
                let main_entitlements = extract_mobileprovision_entitlements(
                    main_provisioning_profile.encoded_profile.as_ref(),
                )
                .map_err(CoreError::new)?;
                for ext in app.bundle.app_extensions() {
                    provisioning_profiles.push((
                        ext.bundle_identifier().unwrap_or_default().to_string(),
                        main_provisioning_profile.clone(),
                        main_entitlements.clone(),
                    ));
                }
            }
            ExtensionsBehavior::RegisterAll => {
                for id in app_ids
                    .into_iter()
                    .filter(|id| id.identifier != main_app_id.identifier)
                {
                    let ext_bundle_id = id.identifier.clone();
                    let profile = dev_session
                        .download_team_provisioning_profile(team, &id, None)
                        .await
                        .map_err(|e| {
                            CoreError::new(format!(
                                "Không tải được Provisioning Profile cho extension {ext_bundle_id}: {e}"
                            ))
                        })?;
                    let entitlements =
                        extract_mobileprovision_entitlements(profile.encoded_profile.as_ref())
                            .map_err(CoreError::new)?;
                    provisioning_profiles.push((ext_bundle_id, profile, entitlements));
                }
            }
        }
    }

    app.bundle
        .write_info()
        .map_err(|e| CoreError::new(format!("Lỗi ghi Info.plist: {e}")))?;
    for ext in app.bundle.app_extensions_mut() {
        ext.write_info()
            .map_err(|e| CoreError::new(format!("Lỗi ghi Info.plist extension: {e}")))?;
    }
    for fw in app.bundle.frameworks_mut() {
        fw.write_info()
            .map_err(|e| CoreError::new(format!("Lỗi ghi Info.plist framework: {e}")))?;
    }

    let op_for_sign = op_name.to_string();
    let app_id_for_sign = app_id.to_string();
    sign::sign(
        &mut app,
        &cert_identity,
        &main_provisioning_profile,
        &mut provisioning_profiles,
        &special,
        team,
        Some(move |p: f32| {
            let op = op_for_sign.clone();
            let id = app_id_for_sign.clone();
            async move {
                update_progress(
                    true,
                    &op,
                    Some(&id),
                    "Đang ký chữ ký & tạo Provisioning Profile...",
                    0.20 + p * 0.35,
                );
            }
        }),
    )
    .await
    .map_err(|e| CoreError::new(format!("Lỗi ký IPA: {e}")))?;

    cleanup_on_err.0 = None;
    Ok(app.bundle.bundle_dir)
}

struct TempBundleCleanup(Option<PathBuf>);

impl Drop for TempBundleCleanup {
    fn drop(&mut self) {
        if let Some(bundle_dir) = &self.0 {
            if let Some(extracted_root) = bundle_dir.parent().and_then(|p| p.parent()) {
                if extracted_root
                    .file_name()
                    .and_then(|n| n.to_str())
                    .is_some_and(|n| n.ends_with("_extracted"))
                {
                    let _ = std::fs::remove_dir_all(extracted_root);
                }
            }
        }
    }
}

pub async fn install_or_refresh_ipa(
    params: SignInstallParams,
    cached_session: Option<DeveloperSession>,
) -> Result<TrackedApp, CoreError> {
    let op_name = if params.existing_app_id.is_some() {
        "refresh"
    } else {
        "install"
    };
    let target_ref = params.existing_app_id.clone();
    update_progress(
        true,
        op_name,
        target_ref.as_deref(),
        "Đang kết nối Loopback VPN...",
        0.05,
    );

    let result =
        install_or_refresh_inner(params, cached_session, op_name, target_ref.as_deref()).await;
    if result.is_err() {
        update_progress(false, op_name, target_ref.as_deref(), "Thất bại", 0.0);
    } else {
        update_progress(false, op_name, target_ref.as_deref(), "Hoàn tất", 1.0);
    }
    result
}

async fn install_or_refresh_inner(
    params: SignInstallParams,
    cached_session: Option<DeveloperSession>,
    op_name: &str,
    target_ref: Option<&str>,
) -> Result<TrackedApp, CoreError> {
    let layout = StorageLayout::new(&params.data_dir).map_err(CoreError::new)?;
    std::fs::create_dir_all(layout.ipas_dir()).map_err(CoreError::new_fs_err)?;
    std::fs::create_dir_all(layout.icons_dir()).map_err(CoreError::new_fs_err)?;

    let provider = build_tcp_provider(&params.data_dir, &params.vpn_ip)?;
    let device_info = tokio::time::timeout(
        std::time::Duration::from_secs(8),
        IdeviceInfo::from_device(&provider),
    )
    .await
    .map_err(|_| {
        CoreError::with_code(
            "VPN_TIMEOUT",
            "Không thể kết nối tới iPhone qua Loopback VPN. Hãy bật StosVPN / LocalDevVPN rồi thử lại.",
        )
    })?
    .map_err(|e| {
        CoreError::with_code(
            "VPN_UNREACHABLE",
            format!("Lỗi kết nối lockdownd ({e}). Hãy kiểm tra VPN & Pairing File."),
        )
    })?;

    // Inspect original metadata BEFORE signing potentially rewrites CFBundleIdentifier.
    let original_meta = crate::ipa::inspect_ipa(&params.ipa_source_path).map_err(CoreError::new)?;

    let existing_apps = layout.load_apps().map_err(CoreError::new)?;
    let existing = params
        .existing_app_id
        .as_ref()
        .and_then(|id| existing_apps.iter().find(|a| &a.id == id))
        .or_else(|| {
            existing_apps
                .iter()
                .find(|a| a.original_bundle_id == original_meta.bundle_id)
        })
        .cloned();

    let app_id = existing
        .as_ref()
        .map(|a| a.id.clone())
        .unwrap_or_else(|| Uuid::new_v4().to_string());
    let auto_refresh_enabled = existing
        .as_ref()
        .map(|a| a.auto_refresh_enabled)
        .unwrap_or(true);
    let is_self_app = existing
        .as_ref()
        .map(|a| a.is_self_app)
        .unwrap_or(app_id == SELF_APP_ID);

    let stored_ipa_path = layout.ipas_dir().join(format!("{app_id}.ipa"));
    if params.ipa_source_path != stored_ipa_path {
        std::fs::copy(&params.ipa_source_path, &stored_ipa_path)
            .map_err(|e| CoreError::new(format!("Không thể sao chép IPA vào bộ nhớ app: {e}")))?;
    }

    let icon_dest = layout.icons_dir().join(format!("{app_id}.png"));
    let icon_path = extract_icon_to_file(&stored_ipa_path, &icon_dest)
        .or_else(|| existing.as_ref().and_then(|a| a.icon_path.clone()));

    let has_credentials = !params.email.trim().is_empty()
        && (!params.spd_base64.trim().is_empty()
            || params.password.as_deref().is_some_and(|p| !p.is_empty()));

    // On initial install, reuse an already-valid Xcode signature & provisioning profile matching
    // this device's UDID so apps like `K_Gallery.ipa` install in-place immediately without
    // Apple ID login or rotating Xcode certs.
    const DIRECT_INSTALL_FRESH_SECS: i64 = 5 * 86_400;
    let direct_profile = if params.existing_app_id.is_none() {
        inspect_presigned_ipa_for_device(&stored_ipa_path, &device_info.udid).filter(|info| {
            let now = now_epoch();
            info.expires_at_epoch > now + DIRECT_INSTALL_FRESH_SECS
                || (!has_credentials && info.expires_at_epoch > now + 300)
        })
    } else {
        None
    };

    let (signed_bundle_dir, profile_info, signed_team_id) =
        if let Some(presigned_profile) = direct_profile {
            update_progress(
                true,
                op_name,
                Some(&app_id),
                "Giữ nguyên chữ ký & Profile Xcode, đang giải nén IPA...",
                0.30,
            );
            let app = Application::new(stored_ipa_path.clone())
                .map_err(|e| CoreError::new(format!("Lỗi giải nén IPA: {e}")))?;
            let bundle_dir = app.bundle.bundle_dir;
            let team_id = presigned_profile.team_id.clone();
            (bundle_dir, presigned_profile, team_id)
        } else {
            if !has_credentials {
                return Err(CoreError::with_code(
                    "AUTH_REQUIRED",
                    "IPA chưa có Provisioning Profile hợp lệ cho iPhone hiện tại. Vui lòng đăng nhập Apple ID để ký.",
                ));
            }

            update_progress(
                true,
                op_name,
                Some(target_ref.unwrap_or(&app_id)),
                "Đang xác thực Apple Developer...",
                0.12,
            );

            let mut dev_session = match cached_session {
                Some(s) => s,
                None => {
                    restore_developer_session(
                        &params.email,
                        &params.spd_base64,
                        params.password.as_deref(),
                        &params.data_dir,
                        &params.anisette_url,
                    )
                    .await?
                }
            };

            let team = dev_session
                .list_teams()
                .await
                .map_err(|e| CoreError::new(format!("Không lấy được Developer Team: {e}")))?
                .into_iter()
                .next()
                .ok_or_else(|| CoreError::new("Tài khoản Apple không có Developer Team khả dụng."))?;

            dev_session
                .ensure_device_registered(&team, &device_info.name, &device_info.udid, None)
                .await
                .map_err(|e| CoreError::new(format!("Không thể đăng ký UDID thiết bị: {e}")))?;

            update_progress(true, op_name, Some(&app_id), "Đang ký chữ ký IPA...", 0.20);

            let bundle_dir = sign_ipa_bundle(
                stored_ipa_path.clone(),
                &params.data_dir,
                &params.email,
                &mut dev_session,
                &team,
                params.reuse_main_extensions,
                params.preferred_bundle_id.as_deref(),
                &device_info.udid,
                op_name,
                &app_id,
            )
            .await?;

            let profile_bytes = std::fs::read(bundle_dir.join("embedded.mobileprovision"))
                .map_err(|e| {
                    CoreError::new(format!(
                        "Không đọc được embedded.mobileprovision sau khi ký: {e}"
                    ))
                })?;
            let profile = parse_mobileprovision(&profile_bytes).map_err(CoreError::new)?;
            (bundle_dir, profile, team.team_id)
        };

    let _cleanup = TempBundleCleanup(Some(signed_bundle_dir.clone()));

    let signed_info_bytes = std::fs::read(signed_bundle_dir.join("Info.plist"))
        .map_err(|e| CoreError::new(format!("Không đọc được Info.plist đã ký: {e}")))?;
    let signed_dict = read_app_info_dict(&signed_info_bytes).map_err(CoreError::new)?;
    let signed_bundle_id = extract_bundle_id(&signed_dict).map_err(CoreError::new)?;
    let display_name = extract_app_name(&signed_dict);
    let version = extract_version(&signed_dict);

    update_progress(true, op_name, Some(&app_id), "Đang cài đặt lên iPhone...", 0.58);

    let tracked = TrackedApp {
        id: app_id.clone(),
        name: display_name,
        original_bundle_id: original_meta.bundle_id,
        signed_bundle_id,
        version,
        ipa_path: stored_ipa_path.to_string_lossy().to_string(),
        icon_path,
        signed_at_epoch: if profile_info.created_at_epoch > 0 {
            profile_info.created_at_epoch
        } else {
            now_epoch()
        },
        expires_at_epoch: profile_info.expires_at_epoch,
        team_id: signed_team_id,
        profile_uuid: Some(profile_info.uuid),
        auto_refresh_enabled,
        is_self_app,
        last_error: None,
    };

    // Persist before InstallationProxy commits so self-reinstall preserves the renewed expiry.
    if is_self_app {
        let _ = layout.upsert_app(tracked.clone());
    }

    let app_id_for_install = Arc::new(app_id.clone());
    let op_for_install = Arc::new(op_name.to_string());
    let install_res = install_signed_bundle(&provider, &signed_bundle_dir, move |pct| {
        let fraction = (pct as f32 / 100.0).clamp(0.0, 1.0);
        update_progress(
            true,
            &op_for_install,
            Some(&app_id_for_install),
            &format!("Đang cài đặt lên iPhone ({pct}%)..."),
            0.58 + fraction * 0.40,
        );
    })
    .await;

    if let Err(err) = install_res {
        if is_self_app {
            if let Some(prev) = existing {
                let _ = layout.upsert_app(prev);
            }
        }
        return Err(err);
    }

    layout.upsert_app(tracked.clone()).map_err(CoreError::new)?;
    Ok(tracked)
}

// 256 KB chunks avoid spiking StosVPN/LocalDevVPN NEPacketTunnelProvider memory cap
// and keep app RAM flat on large IPAs.
const AFC_STREAM_CHUNK_SIZE: usize = 256 * 1024;

/// Computes total byte size of regular files inside an app bundle (minimum 1 to avoid division by zero).
fn compute_bundle_size(root: &Path) -> u64 {
    let mut total: u64 = 0;
    let mut queue = VecDeque::new();
    queue.push_back(root.to_path_buf());

    while let Some(dir) = queue.pop_front() {
        let Ok(entries) = std::fs::read_dir(&dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.is_symlink() {
                continue;
            }
            if meta.is_dir() {
                queue.push_back(path);
            } else if meta.is_file() {
                total = total.saturating_add(meta.len());
            }
        }
    }
    total.max(1)
}

/// Streams a signed `.app` bundle into `PublicStaging/` over AFC using a single reusable buffer.
async fn upload_bundle_via_afc(
    provider: &TcpProvider,
    bundle_dir: &Path,
    staging_dir: &str,
    total_bytes: u64,
    on_progress: &(dyn Fn(u64) + Send + Sync),
) -> Result<(), CoreError> {
    let mut afc = AfcClient::connect(provider).await.map_err(|e| {
        CoreError::new(format!(
            "Lỗi kết nối AFC tới thiết bị: {}",
            format_idevice_error(&e)
        ))
    })?;

    if afc.get_file_info("PublicStaging").await.is_err() {
        afc.mk_dir("PublicStaging").await.map_err(|e| {
            CoreError::new(format!(
                "Lỗi tạo PublicStaging trên thiết bị: {}",
                format_idevice_error(&e)
            ))
        })?;
    }

    // Clear leftover staging folder from any interrupted install before uploading fresh files.
    let _ = afc.remove_all(staging_dir).await;
    afc.mk_dir(staging_dir).await.map_err(|e| {
        CoreError::new(format!(
            "Lỗi tạo thư mục staging trên thiết bị: {}",
            format_idevice_error(&e)
        ))
    })?;

    let mut uploaded: u64 = 0;
    let mut chunk_buf = vec![0u8; AFC_STREAM_CHUNK_SIZE];
    let mut queue = VecDeque::new();
    queue.push_back((bundle_dir.to_path_buf(), staging_dir.to_string()));

    while let Some((local_dir, remote_dir)) = queue.pop_front() {
        let entries = std::fs::read_dir(&local_dir).map_err(|e| {
            CoreError::new(format!(
                "Lỗi đọc thư mục bundle {}: {e}",
                local_dir.display()
            ))
        })?;

        for entry in entries {
            let entry = entry
                .map_err(|e| CoreError::new(format!("Lỗi đọc mục bundle: {e}")))?;
            let name = entry.file_name().to_string_lossy().into_owned();
            if name == "." || name == ".." {
                continue;
            }
            let child_local = entry.path();
            let child_remote = format!("{remote_dir}/{name}");
            let meta = std::fs::symlink_metadata(&child_local).map_err(|e| {
                CoreError::new(format!(
                    "Lỗi đọc metadata {}: {e}",
                    child_local.display()
                ))
            })?;

            if meta.is_symlink() {
                let target = std::fs::read_link(&child_local).map_err(|e| {
                    CoreError::new(format!(
                        "Lỗi đọc symlink {}: {e}",
                        child_local.display()
                    ))
                })?;
                afc.link(
                    target.to_string_lossy().into_owned(),
                    &child_remote,
                    LinkType::Symlink,
                )
                .await
                .map_err(|e| {
                    CoreError::new(format!(
                        "Lỗi tạo symlink AFC {child_remote}: {}",
                        format_idevice_error(&e)
                    ))
                })?;
            } else if meta.is_dir() {
                afc.mk_dir(&child_remote).await.map_err(|e| {
                    CoreError::new(format!(
                        "Lỗi tạo thư mục AFC {child_remote}: {}",
                        format_idevice_error(&e)
                    ))
                })?;
                queue.push_back((child_local, child_remote));
            } else if meta.is_file() {
                let mut local_file = File::open(&child_local).map_err(|e| {
                    CoreError::new(format!(
                        "Lỗi mở file bundle {}: {e}",
                        child_local.display()
                    ))
                })?;
                let mut remote_fd = afc
                    .open(&child_remote, AfcFopenMode::WrOnly)
                    .await
                    .map_err(|e| {
                        CoreError::new(format!(
                            "Lỗi mở file AFC {child_remote}: {}",
                            format_idevice_error(&e)
                        ))
                    })?;

                let mut write_err: Option<CoreError> = None;
                loop {
                    let read_bytes = match local_file.read(&mut chunk_buf) {
                        Ok(0) => break,
                        Ok(n) => n,
                        Err(e) => {
                            write_err = Some(CoreError::new(format!(
                                "Lỗi đọc file {}: {e}",
                                child_local.display()
                            )));
                            break;
                        }
                    };
                    if let Err(e) = remote_fd.write_entire(&chunk_buf[..read_bytes]).await {
                        write_err = Some(CoreError::new(format!(
                            "Lỗi ghi AFC {child_remote}: {}",
                            format_idevice_error(&e)
                        )));
                        break;
                    }
                    uploaded = uploaded.saturating_add(read_bytes as u64);
                    let pct = ((uploaded as f64 / total_bytes as f64) * 70.0)
                        .round()
                        .clamp(0.0, 70.0) as u64;
                    on_progress(pct);
                }

                // Always close the remote AFC file handle even if streaming failed mid-file.
                let close_res = remote_fd.close().await;
                if let Some(err) = write_err {
                    return Err(err);
                }
                close_res.map_err(|e| {
                    CoreError::new(format!(
                        "Lỗi đóng file AFC {child_remote}: {}",
                        format_idevice_error(&e)
                    ))
                })?;
            }
        }
    }

    Ok(())
}

/// Installs a signed `.app` bundle onto the device over Loopback VPN while holding an active
/// `HeartbeatSession` so iOS `lockdownd` keeps `afc` and `installation_proxy` sockets alive.
async fn install_signed_bundle<F>(
    provider: &TcpProvider,
    signed_bundle_dir: &Path,
    on_progress: F,
) -> Result<(), CoreError>
where
    F: Fn(u64) + Send + Sync + 'static,
{
    // Start heartbeat only after CPU-bound sign_app completes so Tokio threads stay free
    // to answer Marco pings while AFC and InstallationProxy run.
    let _heartbeat = start_heartbeat(provider).await?;

    let bundle_name = signed_bundle_dir
        .file_name()
        .and_then(|n| n.to_str())
        .filter(|n| !n.is_empty())
        .unwrap_or("Runner.app");
    let staging_dir = format!("PublicStaging/{bundle_name}");
    let total_bytes = compute_bundle_size(signed_bundle_dir);
    let cb = Arc::new(on_progress);

    if let Err(_first_err) = upload_bundle_via_afc(
        provider,
        signed_bundle_dir,
        &staging_dir,
        total_bytes,
        cb.as_ref(),
    )
    .await
    {
        tokio::time::sleep(Duration::from_millis(200)).await;
        upload_bundle_via_afc(
            provider,
            signed_bundle_dir,
            &staging_dir,
            total_bytes,
            cb.as_ref(),
        )
        .await
        .map_err(|e| CoreError::new(format!("Lỗi cài đặt IPA lên thiết bị: {}", e.message)))?;
    }

    let mut instproxy = InstallationProxyClient::connect(provider).await.map_err(|e| {
        CoreError::new(format!(
            "Lỗi kết nối InstallationProxy trên thiết bị: {}",
            format_idevice_error(&e)
        ))
    })?;

    let options = plist::plist!({
        "PackageType": "Developer"
    });
    instproxy
        .install_with_callback(
            staging_dir,
            Some(options),
            |(pct, progress_cb): (u64, Arc<F>)| async move {
                let mapped = 70 + (pct.min(100) * 30) / 100;
                progress_cb(mapped);
            },
            cb,
        )
        .await
        .map_err(|e| {
            CoreError::new(format!(
                "Lỗi cài đặt IPA lên thiết bị: {}",
                format_idevice_error(&e)
            ))
        })?;

    Ok(())
}

pub fn sync_self_app(data_dir: &Path, bundle_path: &Path) -> Result<SelfAppSyncResult, CoreError> {
    let layout = StorageLayout::new(data_dir).map_err(CoreError::new)?;
    let apps = layout.load_apps().map_err(CoreError::new)?;
    let existing_self = apps.iter().find(|a| a.id == SELF_APP_ID || a.is_self_app).cloned();

    let info_bytes = std::fs::read(bundle_path.join("Info.plist"))
        .map_err(|e| CoreError::new(format!("Không đọc được Info.plist của ứng dụng: {e}")))?;
    let info_dict = read_app_info_dict(&info_bytes).map_err(CoreError::new)?;
    let current_bundle_id = extract_bundle_id(&info_dict).map_err(CoreError::new)?;
    let app_name = extract_app_name(&info_dict);
    let version = extract_version(&info_dict);

    let profile_path = bundle_path.join("embedded.mobileprovision");
    if !profile_path.exists() {
        return Ok(SelfAppSyncResult {
            self_app: existing_self,
            installed_identity: None,
        });
    }

    let profile_bytes = std::fs::read(&profile_path)
        .map_err(|e| CoreError::new(format!("Không đọc được embedded.mobileprovision: {e}")))?;
    let profile = parse_mobileprovision(&profile_bytes).map_err(CoreError::new)?;

    let account_label = profile.developer_cert_cn.clone().unwrap_or_else(|| {
        format!("Apple Development: {} ({})", profile.team_name, profile.team_id)
    });

    let preserve_existing_renewal = existing_self.as_ref().is_some_and(|existing| {
        existing.signed_bundle_id == current_bundle_id
            && existing.team_id == profile.team_id
            && existing.expires_at_epoch > profile.expires_at_epoch
    });

    let effective_signed_at = if preserve_existing_renewal {
        existing_self
            .as_ref()
            .map(|a| a.signed_at_epoch)
            .unwrap_or(profile.created_at_epoch)
    } else if profile.created_at_epoch > 0 {
        profile.created_at_epoch
    } else {
        now_epoch()
    };

    let effective_expires_at = if preserve_existing_renewal {
        existing_self
            .as_ref()
            .map(|a| a.expires_at_epoch)
            .unwrap_or(profile.expires_at_epoch)
    } else {
        profile.expires_at_epoch
    };

    let effective_profile_uuid = if preserve_existing_renewal {
        existing_self
            .as_ref()
            .and_then(|a| a.profile_uuid.clone())
            .unwrap_or_else(|| profile.uuid.clone())
    } else {
        profile.uuid.clone()
    };

    let installed_identity = InstalledDevIdentity {
        account_label,
        email: profile.detected_email.clone(),
        team_id: profile.team_id.clone(),
        team_name: profile.team_name.clone(),
        certificate_tag: profile.certificate_tag.clone(),
        expires_at_epoch: effective_expires_at,
    };

    let team_suffix = format!(".{}", profile.team_id);
    let original_bundle_id = current_bundle_id
        .strip_suffix(&team_suffix)
        .unwrap_or(&current_bundle_id)
        .to_string();

    std::fs::create_dir_all(layout.ipas_dir()).map_err(CoreError::new_fs_err)?;
    std::fs::create_dir_all(layout.icons_dir()).map_err(CoreError::new_fs_err)?;

    let self_ipa_path = layout.ipas_dir().join(format!("{SELF_APP_ID}.ipa"));
    package_app_bundle_to_ipa(bundle_path, &self_ipa_path, Some(&profile.team_id))
        .map_err(CoreError::new)?;

    let icon_dest = layout.icons_dir().join(format!("{SELF_APP_ID}.png"));
    let icon_path = extract_icon_to_file(&self_ipa_path, &icon_dest)
        .or_else(|| existing_self.as_ref().and_then(|a| a.icon_path.clone()));

    let tracked = TrackedApp {
        id: SELF_APP_ID.to_string(),
        name: app_name,
        original_bundle_id,
        signed_bundle_id: current_bundle_id,
        version,
        ipa_path: self_ipa_path.to_string_lossy().to_string(),
        icon_path,
        signed_at_epoch: effective_signed_at,
        expires_at_epoch: effective_expires_at,
        team_id: profile.team_id,
        profile_uuid: Some(effective_profile_uuid),
        auto_refresh_enabled: existing_self
            .as_ref()
            .map(|a| a.auto_refresh_enabled)
            .unwrap_or(true),
        is_self_app: true,
        last_error: None,
    };

    layout.upsert_app(tracked.clone()).map_err(CoreError::new)?;

    Ok(SelfAppSyncResult {
        self_app: Some(tracked),
        installed_identity: Some(installed_identity),
    })
}

fn profiles_share_signing_cert(
    device_profiles: &[ProvisioningProfileInfo],
    tracked: &TrackedApp,
    new_profile: &ProvisioningProfileInfo,
) -> bool {
    if new_profile.developer_cert_sha256.is_empty() {
        return false;
    }

    let bundle_id = if !tracked.signed_bundle_id.is_empty() {
        &tracked.signed_bundle_id
    } else {
        &tracked.original_bundle_id
    };

    let matching: Vec<&ProvisioningProfileInfo> = device_profiles
        .iter()
        .filter(|p| {
            p.bundle_id_suffix == *bundle_id
                || (!tracked.original_bundle_id.is_empty()
                    && p.bundle_id_suffix == tracked.original_bundle_id)
        })
        .collect();

    let current = tracked
        .profile_uuid
        .as_deref()
        .and_then(|uuid| matching.iter().copied().find(|p| p.uuid == uuid))
        .or_else(|| matching.into_iter().max_by_key(|p| p.expires_at_epoch));

    let Some(current) = current else {
        return true;
    };

    if current.developer_cert_sha256.is_empty() {
        return true;
    }

    current
        .developer_cert_sha256
        .iter()
        .any(|sha| new_profile.developer_cert_sha256.contains(sha))
}

enum ProfileRenewOutcome {
    Renewed(TrackedApp),
    NeedsFullResign(String),
}

async fn misagent_install_with_retry(
    misagent: &mut MisagentClient,
    provider: &TcpProvider,
    profile_bytes: Vec<u8>,
) -> Result<(), CoreError> {
    match misagent.install(profile_bytes.clone()).await {
        Ok(()) => Ok(()),
        Err(_) => {
            tokio::time::sleep(Duration::from_millis(200)).await;
            let reconnected = tokio::time::timeout(
                Duration::from_secs(10),
                MisagentClient::connect(provider),
            )
            .await
            .map_err(|_| {
                CoreError::with_code(
                    "VPN_TIMEOUT",
                    "Hết thời gian kết nối lại misagent qua Loopback VPN.",
                )
            })?
            .map_err(|e| {
                CoreError::new(format!(
                    "Lỗi kết nối lại misagent trên thiết bị: {}",
                    format_idevice_error(&e)
                ))
            })?;
            *misagent = reconnected;
            misagent.install(profile_bytes).await.map_err(|e| {
                CoreError::new(format!(
                    "Lỗi cài đặt Provisioning Profile qua misagent: {}",
                    format_idevice_error(&e)
                ))
            })
        }
    }
}

/// Renews the app's 7-day Provisioning Profile in-place via `com.apple.misagent` without calling
/// `installation_proxy`, avoiding process termination (self-app restart) and full IPA reinstalls.
async fn try_renew_profile_via_misagent(
    layout: &StorageLayout,
    app: &TrackedApp,
    provider: &TcpProvider,
    device_udid: &str,
    dev_session: &mut DeveloperSession,
    team: &DeveloperTeam,
) -> Result<ProfileRenewOutcome, CoreError> {
    if !app.team_id.is_empty() && app.team_id != team.team_id {
        return Ok(ProfileRenewOutcome::NeedsFullResign(
            "Ứng dụng được ký bằng Apple Team khác".to_string(),
        ));
    }

    let target_bundle_id = if !app.signed_bundle_id.is_empty() {
        app.signed_bundle_id.clone()
    } else {
        app.original_bundle_id.clone()
    };

    update_progress(
        true,
        "refresh",
        Some(&app.id),
        "Đang tải Provisioning Profile mới từ Apple...",
        0.32,
    );

    let listed = dev_session
        .list_app_ids(team, None)
        .await
        .map_err(|e| CoreError::new(format!("Không lấy được danh sách App ID: {e}")))?;

    let portal_app_id = match listed
        .app_ids
        .iter()
        .find(|id| id.identifier == target_bundle_id)
        .cloned()
    {
        Some(found) => found,
        None => {
            if !target_bundle_id.contains('_')
                && listed.available_quantity.is_none_or(|avail| avail > 0)
            {
                match dev_session
                    .add_app_id(team, &app.name, &target_bundle_id, None)
                    .await
                {
                    Ok(created) => created,
                    Err(_) => {
                        return Ok(ProfileRenewOutcome::NeedsFullResign(format!(
                            "Chưa có App ID {target_bundle_id} trên tài khoản Apple"
                        )));
                    }
                }
            } else {
                return Ok(ProfileRenewOutcome::NeedsFullResign(format!(
                    "Chưa có App ID {target_bundle_id} trên tài khoản Apple"
                )));
            }
        }
    };

    let main_profile = dev_session
        .download_team_provisioning_profile(team, &portal_app_id, None)
        .await
        .map_err(|e| CoreError::new(format!("Lỗi tải Provisioning Profile: {e}")))?;
    let main_raw = main_profile.encoded_profile.as_ref();
    let new_profile = parse_mobileprovision(main_raw).map_err(CoreError::new)?;

    if new_profile.expires_at_epoch <= now_epoch() {
        return Ok(ProfileRenewOutcome::NeedsFullResign(
            "Provisioning Profile tải về đã hết hạn".to_string(),
        ));
    }

    let device_authorized = new_profile.provisions_all_devices
        || new_profile
            .provisioned_devices
            .iter()
            .any(|udid| udid.eq_ignore_ascii_case(device_udid));
    if !device_authorized {
        return Ok(ProfileRenewOutcome::NeedsFullResign(
            "Provisioning Profile chưa bao gồm UDID thiết bị hiện tại".to_string(),
        ));
    }

    update_progress(
        true,
        "refresh",
        Some(&app.id),
        "Đang kiểm tra profile hiện có trên iPhone...",
        0.52,
    );

    let _heartbeat = start_heartbeat(provider).await?;
    let mut misagent = tokio::time::timeout(
        Duration::from_secs(10),
        MisagentClient::connect(provider),
    )
    .await
    .map_err(|_| {
        CoreError::with_code(
            "VPN_TIMEOUT",
            "Hết thời gian kết nối misagent qua Loopback VPN.",
        )
    })?
    .map_err(|e| {
        CoreError::with_code(
            "VPN_UNREACHABLE",
            format!(
                "Không kết nối được misagent qua VPN ({}). Hãy bật StosVPN / LocalDevVPN.",
                format_idevice_error(&e)
            ),
        )
    })?;

    let existing_raw = tokio::time::timeout(Duration::from_secs(10), misagent.copy_all())
        .await
        .map_err(|_| {
            CoreError::with_code(
                "VPN_TIMEOUT",
                "Hết thời gian đọc danh sách profile từ iPhone.",
            )
        })?
        .map_err(|e| {
            CoreError::new(format!(
                "Không đọc được provisioning profiles từ thiết bị: {}",
                format_idevice_error(&e)
            ))
        })?;

    let device_profiles: Vec<ProvisioningProfileInfo> = existing_raw
        .into_iter()
        .filter_map(|raw| parse_mobileprovision(&raw).ok())
        .collect();

    if !profiles_share_signing_cert(&device_profiles, app, &new_profile) {
        return Ok(ProfileRenewOutcome::NeedsFullResign(
            "Chứng chỉ ký cũ đã bị thu hồi hoặc không khớp".to_string(),
        ));
    }

    let ext_prefix = format!("{target_bundle_id}.");
    let mut ext_profiles_to_install: Vec<Vec<u8>> = Vec::new();
    for installed_ext in device_profiles
        .iter()
        .filter(|p| p.team_id == team.team_id && p.bundle_id_suffix.starts_with(&ext_prefix))
    {
        if let Some(ext_app_id) = listed
            .app_ids
            .iter()
            .find(|id| id.identifier == installed_ext.bundle_id_suffix)
        {
            if let Ok(ext_profile) = dev_session
                .download_team_provisioning_profile(team, ext_app_id, None)
                .await
            {
                ext_profiles_to_install.push(ext_profile.encoded_profile.as_ref().to_vec());
            }
        }
    }

    update_progress(
        true,
        "refresh",
        Some(&app.id),
        "Đang cập nhật Provisioning Profile qua misagent...",
        0.72,
    );

    misagent_install_with_retry(&mut misagent, provider, main_raw.to_vec()).await?;
    for ext_bytes in ext_profiles_to_install {
        let _ = misagent_install_with_retry(&mut misagent, provider, ext_bytes).await;
    }

    // Best-effort cleanup of superseded profiles for the same App ID so old expired entries
    // do not clutter device profile storage.
    for old_profile in device_profiles.iter().filter(|p| {
        p.application_identifier == new_profile.application_identifier
            && p.uuid != new_profile.uuid
    }) {
        let _ = misagent.remove(&old_profile.uuid).await;
    }

    let updated = TrackedApp {
        id: app.id.clone(),
        name: app.name.clone(),
        original_bundle_id: app.original_bundle_id.clone(),
        signed_bundle_id: target_bundle_id,
        version: app.version.clone(),
        ipa_path: app.ipa_path.clone(),
        icon_path: app.icon_path.clone(),
        signed_at_epoch: if new_profile.created_at_epoch > 0 {
            new_profile.created_at_epoch
        } else {
            now_epoch()
        },
        expires_at_epoch: new_profile.expires_at_epoch,
        team_id: team.team_id.clone(),
        profile_uuid: Some(new_profile.uuid),
        auto_refresh_enabled: app.auto_refresh_enabled,
        is_self_app: app.is_self_app,
        last_error: None,
    };

    layout.upsert_app(updated.clone()).map_err(CoreError::new)?;
    Ok(ProfileRenewOutcome::Renewed(updated))
}

pub async fn refresh_tracked_app(
    params: RefreshAppParams,
    cached_session: Option<DeveloperSession>,
) -> Result<TrackedApp, CoreError> {
    let target_id = params.app_id.clone();
    let data_dir = params.data_dir.clone();
    update_progress(
        true,
        "refresh",
        Some(&target_id),
        "Đang kết nối Loopback VPN...",
        0.05,
    );

    let result = refresh_tracked_app_inner(params, cached_session).await;
    match &result {
        Ok(_) => update_progress(false, "refresh", Some(&target_id), "Hoàn tất", 1.0),
        Err(err) => {
            update_progress(false, "refresh", Some(&target_id), "Thất bại", 0.0);
            if let Ok(layout) = StorageLayout::new(&data_dir) {
                let _ = layout.set_app_error(&target_id, Some(err.message.clone()));
            }
        }
    }
    result
}

async fn refresh_tracked_app_inner(
    params: RefreshAppParams,
    cached_session: Option<DeveloperSession>,
) -> Result<TrackedApp, CoreError> {
    let layout = StorageLayout::new(&params.data_dir).map_err(CoreError::new)?;
    let apps = layout.load_apps().map_err(CoreError::new)?;
    let app = apps
        .into_iter()
        .find(|a| a.id == params.app_id)
        .ok_or_else(|| CoreError::new("Không tìm thấy ứng dụng cần gia hạn"))?;

    let has_credentials = !params.email.trim().is_empty()
        && (!params.spd_base64.trim().is_empty()
            || params.password.as_deref().is_some_and(|p| !p.is_empty()));
    if !has_credentials {
        return Err(CoreError::with_code(
            "AUTH_REQUIRED",
            "Vui lòng đăng nhập Apple ID để gia hạn chữ ký.",
        ));
    }

    let provider = build_tcp_provider(&params.data_dir, &params.vpn_ip)?;
    let device_info = tokio::time::timeout(
        std::time::Duration::from_secs(8),
        IdeviceInfo::from_device(&provider),
    )
    .await
    .map_err(|_| {
        CoreError::with_code(
            "VPN_TIMEOUT",
            "Không thể kết nối tới iPhone qua Loopback VPN. Hãy bật StosVPN / LocalDevVPN rồi thử lại.",
        )
    })?
    .map_err(|e| {
        CoreError::with_code(
            "VPN_UNREACHABLE",
            format!("Lỗi kết nối lockdownd ({e}). Hãy kiểm tra VPN & Pairing File."),
        )
    })?;

    update_progress(
        true,
        "refresh",
        Some(&app.id),
        "Đang xác thực Apple Developer...",
        0.15,
    );

    let mut dev_session = match cached_session {
        Some(s) => s,
        None => {
            restore_developer_session(
                &params.email,
                &params.spd_base64,
                params.password.as_deref(),
                &params.data_dir,
                &params.anisette_url,
            )
            .await?
        }
    };

    let team = dev_session
        .list_teams()
        .await
        .map_err(|e| CoreError::new(format!("Không lấy được Developer Team: {e}")))?
        .into_iter()
        .next()
        .ok_or_else(|| CoreError::new("Tài khoản Apple không có Developer Team khả dụng."))?;

    dev_session
        .ensure_device_registered(&team, &device_info.name, &device_info.udid, None)
        .await
        .map_err(|e| CoreError::new(format!("Không thể đăng ký UDID thiết bị: {e}")))?;

    match try_renew_profile_via_misagent(
        &layout,
        &app,
        &provider,
        &device_info.udid,
        &mut dev_session,
        &team,
    )
    .await?
    {
        ProfileRenewOutcome::Renewed(updated) => Ok(updated),
        ProfileRenewOutcome::NeedsFullResign(reason) => {
            let Some(resolved_ipa) = layout.resolve_ipa_path(&app.id, &app.ipa_path) else {
                return Err(CoreError::with_code(
                    "IPA_MISSING",
                    format!(
                        "Không thể gia hạn nhanh profile ({reason}) và không tìm thấy file IPA lưu trữ gốc. Hãy cài lại file IPA."
                    ),
                ));
            };

            let fallback_params = SignInstallParams {
                data_dir: params.data_dir,
                ipa_source_path: resolved_ipa,
                existing_app_id: Some(app.id),
                preferred_bundle_id: if app.signed_bundle_id.is_empty() {
                    None
                } else {
                    Some(app.signed_bundle_id)
                },
                email: params.email,
                spd_base64: params.spd_base64,
                password: params.password,
                vpn_ip: params.vpn_ip,
                anisette_url: params.anisette_url,
                reuse_main_extensions: params.reuse_main_extensions,
            };
            install_or_refresh_ipa(fallback_params, Some(dev_session)).await
        }
    }
}

pub async fn refresh_all_expiring(
    data_dir: PathBuf,
    email: String,
    spd_base64: String,
    password: Option<String>,
    vpn_ip: String,
    anisette_url: String,
    threshold_days: u32,
    force_all: bool,
    reuse_main_extensions: bool,
) -> Result<RefreshSummary, CoreError> {
    let layout = StorageLayout::new(&data_dir).map_err(CoreError::new)?;
    let apps = layout.load_apps().map_err(CoreError::new)?;
    let now = now_epoch();

    let mut summary = RefreshSummary {
        refreshed_ids: Vec::new(),
        failed: Vec::new(),
        skipped_ids: Vec::new(),
    };

    let mut due_apps = Vec::new();
    for app in apps {
        if force_all || (app.auto_refresh_enabled && app.needs_refresh(now, threshold_days)) {
            due_apps.push(app);
        } else {
            summary.skipped_ids.push(app.id);
        }
    }

    if due_apps.is_empty() {
        return Ok(summary);
    }

    // Refresh external apps first so if self-app ever hits a full-resign fallback it runs last.
    due_apps.sort_by_key(|a| a.is_self_app);

    // Share one restored DeveloperSession across the batch to minimize Apple GSA hits.
    let shared_session = restore_developer_session(
        &email,
        &spd_base64,
        password.as_deref(),
        &data_dir,
        &anisette_url,
    )
    .await?;

    for app in due_apps {
        let params = RefreshAppParams {
            data_dir: data_dir.clone(),
            app_id: app.id.clone(),
            email: email.clone(),
            spd_base64: spd_base64.clone(),
            password: password.clone(),
            vpn_ip: vpn_ip.clone(),
            anisette_url: anisette_url.clone(),
            reuse_main_extensions,
        };

        match refresh_tracked_app(params, Some(shared_session.clone())).await {
            Ok(updated) => summary.refreshed_ids.push(updated.id),
            Err(err) => {
                summary.failed.push(RefreshFailure {
                    app_id: app.id,
                    app_name: app.name,
                    error: err.message,
                    error_code: err.code.map(ToString::to_string),
                });
            }
        }
    }

    Ok(summary)
}

trait CoreErrorFsExt {
    fn new_fs_err(e: std::io::Error) -> CoreError;
}

impl CoreErrorFsExt for CoreError {
    fn new_fs_err(e: std::io::Error) -> CoreError {
        CoreError::new(format!("Lỗi thao tác thư mục lưu trữ: {e}"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::Engine;
    use base64::prelude::BASE64_STANDARD;
    use std::str::FromStr;
    use x509_cert::Certificate;
    use x509_cert::der::{Decode, Encode};

    #[test]
    fn sync_self_app_registers_bundle_and_dev_identity() {
        let temp_dir = std::env::temp_dir().join(format!("self_sync_{}", uuid::Uuid::new_v4()));
        let data_dir = temp_dir.join("data");
        let bundle_dir = temp_dir.join("Runner.app");
        std::fs::create_dir_all(&bundle_dir).unwrap();

        let info = plist::plist!({
            "CFBundleDisplayName": "IPA Auto Sign",
            "CFBundleIdentifier": "com.ndk.ipa_auto_sign.JQ6JM9Z53G",
            "CFBundleShortVersionString": "1.0.0",
        });
        let mut info_bytes = Vec::new();
        info.to_writer_binary(&mut info_bytes).unwrap();
        std::fs::write(bundle_dir.join("Info.plist"), info_bytes).unwrap();
        std::fs::write(bundle_dir.join("Runner"), b"macho-binary").unwrap();

        let mut cert = Certificate::from_der(
            isideload::sideload::cert_identity::APPLE_WWDR_G3_CERTIFICATE_DER,
        )
        .unwrap();
        cert.tbs_certificate.subject = x509_cert::name::Name::from_str(
            "CN=Apple Development: ngodoan847@gmail.com (JQ6JM9Z53G)",
        )
        .unwrap();
        let cert_b64 = BASE64_STANDARD.encode(cert.to_der().unwrap());

        let xml = format!(
            r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
    <key>CreationDate</key><date>2026-11-25T00:00:00Z</date>
    <key>ExpirationDate</key><date>2026-12-02T00:00:00Z</date>
    <key>DeveloperCertificates</key><array><data>{cert_b64}</data></array>
    <key>Name</key><string>iOS Team Provisioning Profile: com.ndk.ipa_auto_sign</string>
    <key>TeamIdentifier</key><array><string>JQ6JM9Z53G</string></array>
    <key>TeamName</key><string>Ngo Doan</string>
    <key>UUID</key><string>99999999-1111-2222-3333-444444444444</string>
    <key>Entitlements</key>
    <dict><key>application-identifier</key><string>JQ6JM9Z53G.com.ndk.ipa_auto_sign.JQ6JM9Z53G</string></dict>
</dict>
</plist>"#
        );
        std::fs::write(bundle_dir.join("embedded.mobileprovision"), xml.as_bytes()).unwrap();

        let res = sync_self_app(&data_dir, &bundle_dir).expect("sync_self_app");
        let self_app = res.self_app.expect("self_app created");
        assert!(self_app.is_self_app);
        assert_eq!(self_app.id, SELF_APP_ID);
        assert_eq!(self_app.original_bundle_id, "com.ndk.ipa_auto_sign");
        assert_eq!(self_app.signed_bundle_id, "com.ndk.ipa_auto_sign.JQ6JM9Z53G");
        assert!(Path::new(&self_app.ipa_path).exists());

        let id = res.installed_identity.expect("installed_identity");
        assert_eq!(
            id.account_label,
            "Apple Development: ngodoan847@gmail.com (JQ6JM9Z53G)"
        );
        assert_eq!(id.email.as_deref(), Some("ngodoan847@gmail.com"));
        assert_eq!(id.team_id, "JQ6JM9Z53G");

        let _ = std::fs::remove_dir_all(&temp_dir);
    }

    fn fake_cert(serial: &str, name: &str, machine: Option<&str>) -> DevelopmentCertificate {
        DevelopmentCertificate {
            name: Some(name.to_string()),
            certificate_id: Some(serial.to_string()),
            serial_number: Some(serial.to_string()),
            machine_id: None,
            machine_name: machine.map(ToString::to_string),
            cert_content: None,
            certificate_platform: None,
            certificate_type: None,
            status: None,
            status_code: None,
            expiration_date: None,
        }
    }

    #[test]
    fn prioritize_certs_for_revocation_prefers_app_certs_and_deduplicates() {
        let input = vec![
            fake_cert("XCODE_1", "Apple Development", Some("MacBook Pro")),
            fake_cert("IOS_DEV_1", "iOS Development", None),
            fake_cert("APP_1", "iOS Development", Some(SIGNING_MACHINE_NAME)),
            fake_cert("XCODE_1", "Apple Development", Some("MacBook Pro")),
            fake_cert("XCODE_2", "Apple Development", None),
        ];

        let sorted = prioritize_certs_for_revocation(input);
        let serials: Vec<&str> = sorted
            .iter()
            .filter_map(|c| c.serial_number.as_deref())
            .collect();
        assert_eq!(serials, vec!["APP_1", "IOS_DEV_1", "XCODE_1", "XCODE_2"]);
    }

    #[test]
    fn decide_target_bundle_id_preserves_owned_and_scopes_underscores() {
        let mut owned = HashSet::new();
        owned.insert("com.ndk.kAndroidGallery");
        owned.insert("com.vendor.app.TEAM99");

        assert_eq!(
            decide_target_bundle_id("com.ndk.kAndroidGallery", "TEAM99", &owned),
            BundleIdDecision::UseDirect("com.ndk.kAndroidGallery".to_string())
        );
        assert_eq!(
            decide_target_bundle_id("com.ndk.other.TEAM99", "TEAM99", &owned),
            BundleIdDecision::UseDirect("com.ndk.other.TEAM99".to_string())
        );
        assert_eq!(
            decide_target_bundle_id("com.vendor.app", "TEAM99", &owned),
            BundleIdDecision::UseDirect("com.vendor.app.TEAM99".to_string())
        );
        assert_eq!(
            decide_target_bundle_id("com.ndk.bad_id", "TEAM99", &owned),
            BundleIdDecision::UseTeamSuffixed("com.ndk.bad_id.TEAM99".to_string())
        );
        assert_eq!(
            decide_target_bundle_id("com.ndk.brandnew", "TEAM99", &owned),
            BundleIdDecision::TryClaimOriginal
        );
    }

    #[test]
    fn sync_self_app_preserves_newer_misagent_expiry() {
        let temp_dir = std::env::temp_dir().join(format!("self_preserve_{}", uuid::Uuid::new_v4()));
        let data_dir = temp_dir.join("data");
        let bundle_dir = temp_dir.join("Runner.app");
        std::fs::create_dir_all(&bundle_dir).unwrap();

        let info = plist::plist!({
            "CFBundleDisplayName": "IPA Auto Sign",
            "CFBundleIdentifier": "com.ndk.ipa_auto_sign.JQ6JM9Z53G",
            "CFBundleShortVersionString": "1.0.0",
        });
        let mut info_bytes = Vec::new();
        info.to_writer_binary(&mut info_bytes).unwrap();
        std::fs::write(bundle_dir.join("Info.plist"), info_bytes).unwrap();
        std::fs::write(bundle_dir.join("Runner"), b"macho-binary").unwrap();

        let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
    <key>CreationDate</key><date>2026-11-25T00:00:00Z</date>
    <key>ExpirationDate</key><date>2026-12-02T00:00:00Z</date>
    <key>Name</key><string>iOS Team Provisioning Profile: com.ndk.ipa_auto_sign</string>
    <key>TeamIdentifier</key><array><string>JQ6JM9Z53G</string></array>
    <key>TeamName</key><string>Ngo Doan</string>
    <key>UUID</key><string>11111111-1111-1111-1111-111111111111</string>
    <key>Entitlements</key>
    <dict><key>application-identifier</key><string>JQ6JM9Z53G.com.ndk.ipa_auto_sign.JQ6JM9Z53G</string></dict>
</dict>
</plist>"#;
        std::fs::write(bundle_dir.join("embedded.mobileprovision"), xml.as_bytes()).unwrap();

        let first = sync_self_app(&data_dir, &bundle_dir).unwrap();
        let mut renewed = first.self_app.unwrap();
        let embedded_exp = renewed.expires_at_epoch;
        let newer_exp = embedded_exp + 5 * 86_400;
        renewed.expires_at_epoch = newer_exp;
        renewed.signed_at_epoch = newer_exp - 7 * 86_400;
        renewed.profile_uuid = Some("22222222-2222-2222-2222-222222222222".to_string());
        StorageLayout::new(&data_dir).unwrap().upsert_app(renewed).unwrap();

        let second = sync_self_app(&data_dir, &bundle_dir).unwrap();
        let after = second.self_app.unwrap();
        assert_eq!(after.expires_at_epoch, newer_exp);
        assert_eq!(
            after.profile_uuid.as_deref(),
            Some("22222222-2222-2222-2222-222222222222")
        );
        assert_eq!(second.installed_identity.unwrap().expires_at_epoch, newer_exp);

        let _ = std::fs::remove_dir_all(&temp_dir);
    }

    #[test]
    fn profiles_share_signing_cert_detects_overlap_and_revocation() {
        let tracked = TrackedApp {
            id: "app-1".into(),
            name: "Demo".into(),
            original_bundle_id: "com.example.demo".into(),
            signed_bundle_id: "com.example.demo.TEAM1".into(),
            version: "1.0".into(),
            ipa_path: String::new(),
            icon_path: None,
            signed_at_epoch: 100,
            expires_at_epoch: 700,
            team_id: "TEAM1".into(),
            profile_uuid: Some("uuid-old".into()),
            auto_refresh_enabled: true,
            is_self_app: false,
            last_error: None,
        };

        let make_profile = |uuid: &str, certs: Vec<&str>| ProvisioningProfileInfo {
            uuid: uuid.into(),
            name: "Profile".into(),
            team_id: "TEAM1".into(),
            team_name: "Personal Team".into(),
            app_id_name: "Demo".into(),
            application_identifier: "TEAM1.com.example.demo.TEAM1".into(),
            bundle_id_suffix: "com.example.demo.TEAM1".into(),
            developer_cert_cn: None,
            detected_email: None,
            certificate_tag: None,
            created_at_epoch: 100,
            expires_at_epoch: 700,
            provisioned_devices: vec![],
            provisions_all_devices: false,
            developer_cert_sha256: certs.into_iter().map(ToString::to_string).collect(),
        };

        let installed_match = make_profile("uuid-old", vec!["sha-a", "sha-b"]);
        let new_overlapping = make_profile("uuid-new", vec!["sha-b", "sha-c"]);
        let new_disjoint = make_profile("uuid-new", vec!["sha-z"]);

        assert!(profiles_share_signing_cert(&[installed_match.clone()], &tracked, &new_overlapping));
        assert!(!profiles_share_signing_cert(&[installed_match], &tracked, &new_disjoint));
        assert!(profiles_share_signing_cert(&[], &tracked, &new_overlapping));
    }
}
