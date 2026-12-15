use serde::{Deserialize, Serialize};

pub const DEFAULT_VPN_IP: &str = "10.7.0.1";
pub const DEFAULT_ANISETTE_URL: &str = "https://ani.iloader.app";
pub const SEVEN_DAYS_SECS: i64 = 7 * 24 * 60 * 60;
pub const SELF_APP_ID: &str = "self-ipa-auto-sign";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TrackedApp {
    pub id: String,
    pub name: String,
    pub original_bundle_id: String,
    pub signed_bundle_id: String,
    pub version: String,
    pub ipa_path: String,
    pub icon_path: Option<String>,
    pub signed_at_epoch: i64,
    pub expires_at_epoch: i64,
    pub team_id: String,
    pub profile_uuid: Option<String>,
    pub auto_refresh_enabled: bool,
    #[serde(default)]
    pub is_self_app: bool,
    pub last_error: Option<String>,
}

impl TrackedApp {
    pub fn remaining_seconds(&self, now_epoch: i64) -> i64 {
        (self.expires_at_epoch - now_epoch).max(0)
    }

    pub fn remaining_days_ceil(&self, now_epoch: i64) -> i64 {
        let secs = self.expires_at_epoch - now_epoch;
        if secs <= 0 {
            0
        } else {
            (secs + 86_399) / 86_400
        }
    }

    pub fn is_expired(&self, now_epoch: i64) -> bool {
        now_epoch >= self.expires_at_epoch
    }

    pub fn needs_refresh(&self, now_epoch: i64, threshold_days: u32) -> bool {
        let threshold_secs = i64::from(threshold_days) * 86_400;
        self.expires_at_epoch - now_epoch <= threshold_secs
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct IpaMetadata {
    pub name: String,
    pub bundle_id: String,
    pub version: String,
    pub min_os_version: Option<String>,
    pub icon_png_base64: Option<String>,
    #[serde(default)]
    pub file_size_bytes: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ProvisioningProfileInfo {
    pub uuid: String,
    pub name: String,
    pub team_id: String,
    pub team_name: String,
    pub app_id_name: String,
    pub application_identifier: String,
    pub bundle_id_suffix: String,
    pub developer_cert_cn: Option<String>,
    pub detected_email: Option<String>,
    pub certificate_tag: Option<String>,
    pub created_at_epoch: i64,
    pub expires_at_epoch: i64,
    #[serde(default)]
    pub provisioned_devices: Vec<String>,
    #[serde(default)]
    pub provisions_all_devices: bool,
    #[serde(default)]
    pub developer_cert_sha256: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InstalledDevIdentity {
    pub account_label: String,
    pub email: Option<String>,
    pub team_id: String,
    pub team_name: String,
    pub certificate_tag: Option<String>,
    pub expires_at_epoch: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SelfAppSyncResult {
    pub self_app: Option<TrackedApp>,
    pub installed_identity: Option<InstalledDevIdentity>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportedAccountResult {
    pub file_path: String,
    pub file_name: String,
    pub account_label: String,
    pub encrypted: bool,
    pub includes_pairing: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AccountFilePreview {
    pub account_label: String,
    pub email: String,
    pub team_id: String,
    pub team_name: String,
    pub exported_at_epoch: i64,
    pub encrypted: bool,
    pub includes_pairing: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportedAccountResult {
    pub session: AuthSessionDto,
    pub account_label: String,
    pub anisette_url: String,
    pub restored_pairing: Option<PairingSummary>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PairingSummary {
    pub udid: Option<String>,
    pub host_id: String,
    pub wifi_mac_address: String,
    pub path: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceStatus {
    pub connected: bool,
    pub device_name: Option<String>,
    pub udid: Option<String>,
    pub pairing_valid: bool,
    pub error: Option<String>,
    pub error_code: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct OperationProgress {
    pub active: bool,
    pub operation: String,
    pub target_id: Option<String>,
    pub stage: String,
    pub progress: f32,
}

impl Default for OperationProgress {
    fn default() -> Self {
        Self {
            active: false,
            operation: String::new(),
            target_id: None,
            stage: String::new(),
            progress: 0.0,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TrustedPhoneDto {
    pub id: u32,
    pub number_with_dial_code: String,
    pub last_two_digits: String,
    pub push_mode: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TwoFactorPromptDto {
    pub unknown: bool,
    pub sms: bool,
    pub last_error: Option<String>,
    pub selected_number_id: Option<u32>,
    pub numbers: Vec<TrustedPhoneDto>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AuthSessionDto {
    pub email: String,
    pub first_name: String,
    pub last_name: String,
    pub team_id: String,
    pub team_name: String,
    pub spd_base64: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AuthPollResponse {
    pub state: String,
    pub two_factor: Option<TwoFactorPromptDto>,
    pub session: Option<AuthSessionDto>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RefreshFailure {
    pub app_id: String,
    pub app_name: String,
    pub error: String,
    pub error_code: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RefreshSummary {
    pub refreshed_ids: Vec<String>,
    pub failed: Vec<RefreshFailure>,
    pub skipped_ids: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FfiEnvelope<T> {
    pub ok: bool,
    pub data: Option<T>,
    pub error: Option<String>,
    pub error_code: Option<String>,
}

impl<T: Serialize> FfiEnvelope<T> {
    pub fn success(data: T) -> Self {
        Self {
            ok: true,
            data: Some(data),
            error: None,
            error_code: None,
        }
    }

    pub fn failure(error: impl Into<String>, error_code: Option<&str>) -> Self {
        Self {
            ok: false,
            data: None,
            error: Some(error.into()),
            error_code: error_code.map(ToString::to_string),
        }
    }
}

#[derive(Debug, Clone)]
pub struct CoreError {
    pub code: Option<&'static str>,
    pub message: String,
}

impl CoreError {
    pub fn new(message: impl Into<String>) -> Self {
        Self {
            code: None,
            message: message.into(),
        }
    }

    pub fn with_code(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code: Some(code),
            message: message.into(),
        }
    }
}

impl std::fmt::Display for CoreError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_app(expires_at_epoch: i64) -> TrackedApp {
        TrackedApp {
            id: "1".into(),
            name: "Demo".into(),
            original_bundle_id: "com.example.demo".into(),
            signed_bundle_id: "com.example.demo.TEAM123".into(),
            version: "1.0.0".into(),
            ipa_path: "/tmp/demo.ipa".into(),
            icon_path: None,
            signed_at_epoch: expires_at_epoch - SEVEN_DAYS_SECS,
            expires_at_epoch,
            team_id: "TEAM123".into(),
            profile_uuid: Some("uuid".into()),
            auto_refresh_enabled: true,
            is_self_app: false,
            last_error: None,
        }
    }

    #[test]
    fn expiry_math_handles_boundaries() {
        let now = 1_700_000_000;
        let full = sample_app(now + SEVEN_DAYS_SECS);
        assert_eq!(full.remaining_days_ceil(now), 7);
        assert!(!full.is_expired(now));
        assert!(!full.needs_refresh(now, 2));

        let almost_two_days = sample_app(now + 2 * 86_400);
        assert_eq!(almost_two_days.remaining_days_ceil(now), 2);
        assert!(almost_two_days.needs_refresh(now, 2));

        let partial_day = sample_app(now + 3600);
        assert_eq!(partial_day.remaining_days_ceil(now), 1);
        assert!(!partial_day.is_expired(now));

        let expired = sample_app(now - 60);
        assert_eq!(expired.remaining_seconds(now), 0);
        assert_eq!(expired.remaining_days_ceil(now), 0);
        assert!(expired.is_expired(now));
        assert!(expired.needs_refresh(now, 2));
    }
}
