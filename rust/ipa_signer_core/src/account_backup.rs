use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use aes_gcm::{
    Aes256Gcm, Nonce,
    aead::{Aead, KeyInit},
};
use base64::Engine;
use base64::prelude::BASE64_STANDARD;
use idevice::pairing_file::PairingFile;
use isideload::anisette::remote_v3::ANISETTE_STATE_KEY;
use isideload::util::fs_storage::FsStorage;
use isideload::util::storage::SideloadingStorage;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::models::{
    AccountFilePreview, AuthSessionDto, CoreError, DEFAULT_ANISETTE_URL, ExportedAccountResult,
    ImportedAccountResult, PairingSummary,
};
use crate::storage::StorageLayout;

const FORMAT_VERSION: &str = "ipa_auto_sign_account_v1";
const PBKDF2_ITERS: u32 = 100_000;

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct AccountBackupEnvelope {
    format: String,
    exported_at_epoch: i64,
    account_label: String,
    email: String,
    team_id: String,
    team_name: String,
    encrypted: bool,
    includes_pairing: bool,
    salt_base64: Option<String>,
    nonce_base64: Option<String>,
    payload_base64: String,
}

#[derive(Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct AccountBackupPayload {
    email: String,
    first_name: String,
    last_name: String,
    team_id: String,
    team_name: String,
    account_label: String,
    spd_base64: String,
    #[serde(default)]
    password: Option<String>,
    anisette_url: String,
    anisette_state_base64: Option<String>,
    dev_private_key_base64: Option<String>,
    pairing_file_base64: Option<String>,
}

pub struct ExportAccountParams {
    pub data_dir: std::path::PathBuf,
    pub email: String,
    pub first_name: String,
    pub last_name: String,
    pub team_id: String,
    pub team_name: String,
    pub account_label: Option<String>,
    pub spd_base64: String,
    pub password: Option<String>,
    pub anisette_url: String,
    pub passphrase: Option<String>,
    pub include_pairing: bool,
}

pub fn format_account_label(email: &str, team_id: &str, custom: Option<&str>) -> String {
    if let Some(label) = custom.map(str::trim).filter(|s| !s.is_empty()) {
        return label.to_string();
    }
    format!("{email} ({team_id})")
}

pub fn export_account(params: ExportAccountParams) -> Result<ExportedAccountResult, CoreError> {
    let layout = StorageLayout::new(&params.data_dir).map_err(CoreError::new)?;
    let store = FsStorage::new(layout.isideload_store_dir());

    let anisette_state_base64 = store
        .retrieve_data(ANISETTE_STATE_KEY)
        .map_err(|e| CoreError::new(format!("Không thể đọc Anisette state: {e}")))?
        .map(|bytes| BASE64_STANDARD.encode(bytes));

    let key_key = format!("{}/key", email_hash_hex(&params.email));
    let dev_private_key_base64 = store
        .retrieve_data(&key_key)
        .map_err(|e| CoreError::new(format!("Không thể đọc private key ký IPA: {e}")))?
        .map(|bytes| BASE64_STANDARD.encode(bytes));

    let pairing_file_base64 = if params.include_pairing && layout.pairing_file_path().exists() {
        let bytes = std::fs::read(layout.pairing_file_path())
            .map_err(|e| CoreError::new(format!("Không thể đọc Pairing File: {e}")))?;
        Some(BASE64_STANDARD.encode(bytes))
    } else {
        None
    };

    let includes_pairing = pairing_file_base64.is_some();
    let account_label = format_account_label(
        &params.email,
        &params.team_id,
        params.account_label.as_deref(),
    );

    let latest_spd_base64 = store
        .retrieve_data(&latest_spd_key(&params.email))
        .ok()
        .flatten()
        .filter(|bytes| !bytes.is_empty())
        .map(|bytes| BASE64_STANDARD.encode(bytes));
    let effective_spd_base64 = latest_spd_base64.unwrap_or(params.spd_base64);

    let passphrase = params
        .passphrase
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToString::to_string);

    // Only embed the Apple ID password inside AES-256-GCM encrypted backups so plaintext exports
    // never leak raw credentials on disk or in AirDrop/iCloud transfers.
    let embedded_password = if passphrase.is_some() {
        params.password.filter(|p| !p.is_empty())
    } else {
        None
    };

    let payload = AccountBackupPayload {
        email: params.email.clone(),
        first_name: params.first_name,
        last_name: params.last_name,
        team_id: params.team_id.clone(),
        team_name: params.team_name.clone(),
        account_label: account_label.clone(),
        spd_base64: effective_spd_base64,
        password: embedded_password,
        anisette_url: if params.anisette_url.trim().is_empty() {
            DEFAULT_ANISETTE_URL.to_string()
        } else {
            params.anisette_url.trim().to_string()
        },
        anisette_state_base64,
        dev_private_key_base64,
        pairing_file_base64,
    };

    let payload_json = serde_json::to_vec(&payload)
        .map_err(|e| CoreError::new(format!("Lỗi đóng gói dữ liệu tài khoản: {e}")))?;

    let (encrypted, salt_base64, nonce_base64, payload_base64) = match passphrase.as_deref() {
        Some(pw) => {
            let mut salt = [0u8; 16];
            let mut nonce_bytes = [0u8; 12];
            rand::thread_rng().fill_bytes(&mut salt);
            rand::thread_rng().fill_bytes(&mut nonce_bytes);

            let key = derive_key(pw, &salt);
            let cipher = Aes256Gcm::new(&key.into());
            let nonce = Nonce::from(nonce_bytes);
            let ciphertext = cipher
                .encrypt(&nonce, payload_json.as_ref())
                .map_err(|e| CoreError::new(format!("Không thể mã hoá file tài khoản: {e}")))?;

            (
                true,
                Some(BASE64_STANDARD.encode(salt)),
                Some(BASE64_STANDARD.encode(nonce_bytes)),
                BASE64_STANDARD.encode(ciphertext),
            )
        }
        None => (false, None, None, BASE64_STANDARD.encode(payload_json)),
    };

    let now_epoch = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);

    let envelope = AccountBackupEnvelope {
        format: FORMAT_VERSION.to_string(),
        exported_at_epoch: now_epoch,
        account_label: account_label.clone(),
        email: params.email.clone(),
        team_id: params.team_id.clone(),
        team_name: params.team_name,
        encrypted,
        includes_pairing,
        salt_base64,
        nonce_base64,
        payload_base64,
    };

    let exports_dir = layout.root().join("exports");
    std::fs::create_dir_all(&exports_dir)
        .map_err(|e| CoreError::new(format!("Không thể tạo thư mục exports: {e}")))?;

    let file_name = format!(
        "{}_{}.ipasignaccount",
        sanitize_filename(&params.email),
        sanitize_filename(&params.team_id)
    );
    let dest_path = exports_dir.join(&file_name);
    let serialized = serde_json::to_string_pretty(&envelope)
        .map_err(|e| CoreError::new(format!("Lỗi serialize file tài khoản: {e}")))?;
    std::fs::write(&dest_path, serialized)
        .map_err(|e| CoreError::new(format!("Không thể ghi file tài khoản: {e}")))?;

    Ok(ExportedAccountResult {
        file_path: dest_path.to_string_lossy().to_string(),
        file_name,
        account_label,
        encrypted,
        includes_pairing,
    })
}

pub fn inspect_account_file(file_path: &Path) -> Result<AccountFilePreview, CoreError> {
    let envelope = read_envelope(file_path)?;
    Ok(AccountFilePreview {
        account_label: envelope.account_label,
        email: envelope.email,
        team_id: envelope.team_id,
        team_name: envelope.team_name,
        exported_at_epoch: envelope.exported_at_epoch,
        encrypted: envelope.encrypted,
        includes_pairing: envelope.includes_pairing,
    })
}

pub fn import_account(
    data_dir: &Path,
    file_path: &Path,
    passphrase: Option<&str>,
) -> Result<ImportedAccountResult, CoreError> {
    let envelope = read_envelope(file_path)?;
    let raw_bytes = BASE64_STANDARD
        .decode(&envelope.payload_base64)
        .map_err(|_| CoreError::with_code("INVALID_ACCOUNT_FILE", "File tài khoản bị hỏng (base64 lỗi)."))?;

    let plaintext = if envelope.encrypted {
        let pw = passphrase
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .ok_or_else(|| {
                CoreError::with_code(
                    "PASSPHRASE_REQUIRED",
                    "File tài khoản được bảo vệ bằng mật khẩu. Vui lòng nhập mật khẩu để mở khoá.",
                )
            })?;

        let salt_b64 = envelope.salt_base64.as_deref().ok_or_else(|| {
            CoreError::with_code("INVALID_ACCOUNT_FILE", "File tài khoản thiếu salt mã hoá.")
        })?;
        let nonce_b64 = envelope.nonce_base64.as_deref().ok_or_else(|| {
            CoreError::with_code("INVALID_ACCOUNT_FILE", "File tài khoản thiếu nonce mã hoá.")
        })?;

        let salt = BASE64_STANDARD
            .decode(salt_b64)
            .map_err(|_| CoreError::with_code("INVALID_ACCOUNT_FILE", "Salt mã hoá không hợp lệ."))?;
        let nonce_vec = BASE64_STANDARD
            .decode(nonce_b64)
            .map_err(|_| CoreError::with_code("INVALID_ACCOUNT_FILE", "Nonce mã hoá không hợp lệ."))?;
        let nonce_arr: [u8; 12] = nonce_vec
            .try_into()
            .map_err(|_| CoreError::with_code("INVALID_ACCOUNT_FILE", "Độ dài nonce không hợp lệ."))?;

        let key = derive_key(pw, &salt);
        let cipher = Aes256Gcm::new(&key.into());
        let nonce = Nonce::from(nonce_arr);
        cipher.decrypt(&nonce, raw_bytes.as_ref()).map_err(|_| {
            CoreError::with_code(
                "INVALID_PASSPHRASE",
                "Mật khẩu mở khoá file tài khoản không đúng hoặc file bị hỏng.",
            )
        })?
    } else {
        raw_bytes
    };

    let payload: AccountBackupPayload = serde_json::from_slice(&plaintext).map_err(|e| {
        CoreError::with_code(
            "INVALID_ACCOUNT_FILE",
            format!("Không thể giải mã nội dung tài khoản: {e}"),
        )
    })?;

    if payload.email.trim().is_empty() || payload.spd_base64.trim().is_empty() {
        return Err(CoreError::with_code(
            "INVALID_ACCOUNT_FILE",
            "File tài khoản thiếu thông tin phiên Apple ID.",
        ));
    }

    let layout = StorageLayout::new(data_dir).map_err(CoreError::new)?;
    let store_dir = layout.isideload_store_dir();
    std::fs::create_dir_all(&store_dir)
        .map_err(|e| CoreError::new(format!("Không thể tạo thư mục store: {e}")))?;
    let store = FsStorage::new(store_dir);

    if let Some(ani_b64) = payload.anisette_state_base64.as_deref() {
        let ani_bytes = BASE64_STANDARD.decode(ani_b64).map_err(|_| {
            CoreError::with_code("INVALID_ACCOUNT_FILE", "Anisette state trong file bị hỏng.")
        })?;
        store
            .store_data(ANISETTE_STATE_KEY, &ani_bytes)
            .map_err(|e| CoreError::new(format!("Không thể khôi phục Anisette state: {e}")))?;
    }

    if let Some(key_b64) = payload.dev_private_key_base64.as_deref() {
        let key_bytes = BASE64_STANDARD.decode(key_b64).map_err(|_| {
            CoreError::with_code("INVALID_ACCOUNT_FILE", "Private key trong file bị hỏng.")
        })?;
        let key_path = format!("{}/key", email_hash_hex(&payload.email));
        store
            .store_data(&key_path, &key_bytes)
            .map_err(|e| CoreError::new(format!("Không thể khôi phục private key: {e}")))?;
    }

    if let Ok(spd_bytes) = BASE64_STANDARD.decode(&payload.spd_base64) {
        if !spd_bytes.is_empty() {
            store
                .store_data(&latest_spd_key(&payload.email), &spd_bytes)
                .map_err(|e| CoreError::new(format!("Không thể khôi phục SPD cache: {e}")))?;
        }
    }

    let restored_pairing = if let Some(pairing_b64) = payload.pairing_file_base64.as_deref() {
        let pairing_bytes = BASE64_STANDARD.decode(pairing_b64).map_err(|_| {
            CoreError::with_code("INVALID_ACCOUNT_FILE", "Pairing File trong gói sao lưu bị hỏng.")
        })?;
        let pairing = PairingFile::from_bytes(&pairing_bytes).map_err(|e| {
            CoreError::with_code(
                "INVALID_ACCOUNT_FILE",
                format!("Pairing File trong gói sao lưu không hợp lệ: {e}"),
            )
        })?;
        std::fs::write(layout.pairing_file_path(), &pairing_bytes)
            .map_err(|e| CoreError::new(format!("Không thể ghi Pairing File: {e}")))?;
        Some(PairingSummary {
            udid: pairing.udid,
            host_id: pairing.host_id,
            wifi_mac_address: pairing.wifi_mac_address,
            path: layout.pairing_file_path().to_string_lossy().to_string(),
        })
    } else {
        None
    };

    Ok(ImportedAccountResult {
        session: AuthSessionDto {
            email: payload.email,
            first_name: payload.first_name,
            last_name: payload.last_name,
            team_id: payload.team_id,
            team_name: payload.team_name,
            spd_base64: payload.spd_base64,
            password: payload.password,
        },
        account_label: payload.account_label,
        anisette_url: payload.anisette_url,
        restored_pairing,
    })
}

fn read_envelope(file_path: &Path) -> Result<AccountBackupEnvelope, CoreError> {
    let raw = std::fs::read_to_string(file_path)
        .map_err(|e| CoreError::new(format!("Không thể đọc file tài khoản: {e}")))?;
    let envelope: AccountBackupEnvelope = serde_json::from_str(&raw).map_err(|e| {
        CoreError::with_code(
            "INVALID_ACCOUNT_FILE",
            format!("File không đúng định dạng .ipasignaccount: {e}"),
        )
    })?;
    if envelope.format != FORMAT_VERSION {
        return Err(CoreError::with_code(
            "INVALID_ACCOUNT_FILE",
            format!("Phiên bản file tài khoản không hỗ trợ: {}", envelope.format),
        ));
    }
    Ok(envelope)
}

fn derive_key(passphrase: &str, salt: &[u8]) -> [u8; 32] {
    let mut key = [0u8; 32];
    pbkdf2::pbkdf2_hmac::<Sha256>(passphrase.as_bytes(), salt, PBKDF2_ITERS, &mut key);
    key
}

pub(crate) fn email_hash_hex(email: &str) -> String {
    let mut hasher = Sha256::new();
    hasher.update(email.as_bytes());
    hex::encode(hasher.finalize())
}

pub(crate) fn latest_spd_key(email: &str) -> String {
    format!("{}/latest_spd", email_hash_hex(email))
}

fn sanitize_filename(input: &str) -> String {
    input
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { '_' })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encrypted_and_plain_account_export_import_roundtrip() {
        let src_dir = std::env::temp_dir().join(format!("acct_src_{}", uuid::Uuid::new_v4()));
        let dst_dir = std::env::temp_dir().join(format!("acct_dst_{}", uuid::Uuid::new_v4()));
        let src_layout = StorageLayout::new(&src_dir).unwrap();
        let src_store_dir = src_layout.isideload_store_dir();
        std::fs::create_dir_all(&src_store_dir).unwrap();

        let store = FsStorage::new(src_store_dir);
        store
            .store_data(ANISETTE_STATE_KEY, b"fake-anisette-adi-pb")
            .unwrap();
        store
            .store_data(
                &format!("{}/key", email_hash_hex("ngodoan847@gmail.com")),
                b"fake-rsa-pkcs8-key",
            )
            .unwrap();

        let exported = export_account(ExportAccountParams {
            data_dir: src_dir.clone(),
            email: "ngodoan847@gmail.com".into(),
            first_name: "Ngo".into(),
            last_name: "Doan".into(),
            team_id: "JQ6JM9Z53G".into(),
            team_name: "Ngo Doan".into(),
            account_label: Some("Apple Development: ngodoan847@gmail.com (JQ6JM9Z53G)".into()),
            spd_base64: "c3BkX3Rva2Vu".into(),
            password: Some("my_apple_pw".into()),
            anisette_url: "https://ani.iloader.app".into(),
            passphrase: Some("secret123".into()),
            include_pairing: false,
        })
        .unwrap();

        assert!(exported.encrypted);
        let export_path = Path::new(&exported.file_path);
        let preview = inspect_account_file(export_path).unwrap();
        assert_eq!(
            preview.account_label,
            "Apple Development: ngodoan847@gmail.com (JQ6JM9Z53G)"
        );
        assert!(preview.encrypted);

        let wrong = import_account(&dst_dir, export_path, Some("wrong"));
        assert_eq!(wrong.unwrap_err().code, Some("INVALID_PASSPHRASE"));

        let imported = import_account(&dst_dir, export_path, Some("secret123")).unwrap();
        assert_eq!(imported.session.email, "ngodoan847@gmail.com");
        assert_eq!(imported.session.team_id, "JQ6JM9Z53G");
        assert_eq!(imported.session.spd_base64, "c3BkX3Rva2Vu");
        assert_eq!(imported.session.password.as_deref(), Some("my_apple_pw"));

        let dst_layout = StorageLayout::new(&dst_dir).unwrap();
        let dst_store = FsStorage::new(dst_layout.isideload_store_dir());
        assert_eq!(
            dst_store.retrieve_data(ANISETTE_STATE_KEY).unwrap(),
            Some(b"fake-anisette-adi-pb".to_vec())
        );
        assert_eq!(
            dst_store
                .retrieve_data(&format!("{}/key", email_hash_hex("ngodoan847@gmail.com")))
                .unwrap(),
            Some(b"fake-rsa-pkcs8-key".to_vec())
        );
        assert_eq!(
            dst_store
                .retrieve_data(&latest_spd_key("ngodoan847@gmail.com"))
                .unwrap(),
            Some(b"spd_token".to_vec())
        );

        // Unencrypted roundtrip: raw password must never be stored in plaintext backups
        let plain_export = export_account(ExportAccountParams {
            data_dir: src_dir.clone(),
            email: "ngodoan847@gmail.com".into(),
            first_name: "Ngo".into(),
            last_name: "Doan".into(),
            team_id: "JQ6JM9Z53G".into(),
            team_name: "Ngo Doan".into(),
            account_label: None,
            spd_base64: "c3BkX3Rva2Vu".into(),
            password: Some("my_apple_pw".into()),
            anisette_url: "https://ani.iloader.app".into(),
            passphrase: None,
            include_pairing: false,
        })
        .unwrap();
        assert!(!plain_export.encrypted);
        let plain_imp = import_account(&dst_dir, Path::new(&plain_export.file_path), None).unwrap();
        assert_eq!(plain_imp.account_label, "ngodoan847@gmail.com (JQ6JM9Z53G)");
        assert!(plain_imp.session.password.is_none());

        let _ = std::fs::remove_dir_all(&src_dir);
        let _ = std::fs::remove_dir_all(&dst_dir);
    }
}
