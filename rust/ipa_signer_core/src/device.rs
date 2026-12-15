use std::error::Error as StdError;
use std::net::IpAddr;
use std::path::Path;
use std::time::Duration;

use idevice::{
    IdeviceError, IdeviceService,
    heartbeat::HeartbeatClient,
    lockdown::LockdownClient,
    misagent::MisagentClient,
    pairing_file::PairingFile,
    provider::{IdeviceProvider, TcpProvider},
};
use tokio::sync::oneshot;

use crate::ipa::parse_mobileprovision;
use crate::models::{CoreError, DEFAULT_VPN_IP, DeviceStatus, PairingSummary, TrackedApp};
use crate::storage::StorageLayout;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(6);
const HEARTBEAT_SETUP_TIMEOUT: Duration = Duration::from_secs(10);

/// Formats `IdeviceError` together with its underlying OS/TLS `source()` (for example,
/// `IdeviceError::Socket(io::Error)` omits the OS error code in its default `Display`).
pub fn format_idevice_error(err: &IdeviceError) -> String {
    match err.source() {
        Some(src) => format!("{err} ({src})"),
        None => err.to_string(),
    }
}

/// RAII guard keeping an active `com.apple.mobile.heartbeat` Marco/Polo loop alive while
/// secondary TCP `lockdownd` services (`afc`, `installation_proxy`, `misagent`) are open.
pub struct HeartbeatSession {
    stop_tx: Option<oneshot::Sender<()>>,
    handle: tokio::task::JoinHandle<()>,
}

impl Drop for HeartbeatSession {
    fn drop(&mut self) {
        if let Some(tx) = self.stop_tx.take() {
            let _ = tx.send(());
        }
        self.handle.abort();
    }
}

/// Connects to `com.apple.mobile.heartbeat` and completes the first Marco/Polo exchange
/// before returning so iOS `lockdownd` does not immediately drop subsequent service sockets.
pub async fn start_heartbeat(provider: &TcpProvider) -> Result<HeartbeatSession, CoreError> {
    let (mut hb, mut interval) = tokio::time::timeout(HEARTBEAT_SETUP_TIMEOUT, async {
        let mut client = HeartbeatClient::connect(provider).await.map_err(|e| {
            CoreError::with_code(
                "VPN_UNREACHABLE",
                format!(
                    "Không kết nối được dịch vụ heartbeat trên iPhone ({}). Hãy kiểm tra StosVPN / LocalDevVPN & Pairing File.",
                    format_idevice_error(&e)
                ),
            )
        })?;
        // Complete the initial Marco/Polo handshake before opening AFC/Misagent/InstallProxy
        // so lockdownd marks the TCP host session active.
        let interval = client.get_marco(15).await.map_err(|e| {
            CoreError::with_code(
                "VPN_UNREACHABLE",
                format!("Lỗi nhận heartbeat Marco từ iPhone: {}", format_idevice_error(&e)),
            )
        })?;
        client.send_polo().await.map_err(|e| {
            CoreError::with_code(
                "VPN_UNREACHABLE",
                format!("Lỗi gửi heartbeat Polo tới iPhone: {}", format_idevice_error(&e)),
            )
        })?;
        Ok::<(HeartbeatClient, u64), CoreError>((client, interval))
    })
    .await
    .map_err(|_| {
        CoreError::with_code(
            "VPN_TIMEOUT",
            "Hết thời gian thiết lập heartbeat qua Loopback VPN. Hãy bật StosVPN / LocalDevVPN rồi thử lại.",
        )
    })??;

    // Brief settle window so lockdownd processes the first Polo on the utun loopback before
    // opening secondary service sockets.
    tokio::time::sleep(Duration::from_millis(50)).await;

    let (stop_tx, mut stop_rx) = oneshot::channel::<()>();
    let handle = tokio::spawn(async move {
        loop {
            let wait_secs = interval.max(1).saturating_add(5);
            tokio::select! {
                _ = &mut stop_rx => break,
                res = hb.get_marco(wait_secs) => {
                    match res {
                        Ok(next_interval) => {
                            interval = next_interval;
                            if let Err(e) = hb.send_polo().await {
                                tracing::debug!("Heartbeat send_polo ended: {}", format_idevice_error(&e));
                                break;
                            }
                        }
                        Err(e) => {
                            tracing::debug!("Heartbeat get_marco ended: {}", format_idevice_error(&e));
                            break;
                        }
                    }
                }
            }
        }
    });

    Ok(HeartbeatSession {
        stop_tx: Some(stop_tx),
        handle,
    })
}

pub fn import_pairing_file(src_path: &Path, data_dir: &Path) -> Result<PairingSummary, CoreError> {
    let layout = StorageLayout::new(data_dir).map_err(CoreError::new)?;
    let bytes = std::fs::read(src_path)
        .map_err(|e| CoreError::new(format!("Không thể đọc file pairing: {e}")))?;

    let pairing = PairingFile::from_bytes(&bytes).map_err(|e| {
        CoreError::with_code(
            "INVALID_PAIRING_FILE",
            format!("File pairing không hợp lệ (.mobiledevicepairing): {e}"),
        )
    })?;

    let summary = PairingSummary {
        udid: pairing.udid.clone(),
        host_id: pairing.host_id.clone(),
        wifi_mac_address: pairing.wifi_mac_address.clone(),
        path: layout.pairing_file_path().to_string_lossy().to_string(),
    };

    std::fs::write(layout.pairing_file_path(), bytes)
        .map_err(|e| CoreError::new(format!("Không thể lưu file pairing: {e}")))?;

    Ok(summary)
}

pub fn build_tcp_provider(data_dir: &Path, vpn_ip: &str) -> Result<TcpProvider, CoreError> {
    let layout = StorageLayout::new(data_dir).map_err(CoreError::new)?;
    let pairing_path = layout.pairing_file_path();
    if !pairing_path.exists() {
        return Err(CoreError::with_code(
            "PAIRING_MISSING",
            "Chưa có Pairing File. Vui lòng tạo bằng idevice_pair / JitterbugPair và import trong Cài đặt.",
        ));
    }

    let ip_str = if vpn_ip.trim().is_empty() {
        DEFAULT_VPN_IP
    } else {
        vpn_ip.trim()
    };
    let addr: IpAddr = ip_str
        .parse()
        .map_err(|e| CoreError::new(format!("Địa chỉ IP Loopback VPN không hợp lệ ({ip_str}): {e}")))?;

    let pairing_file = PairingFile::read_from_file(&pairing_path).map_err(|e| {
        CoreError::with_code(
            "INVALID_PAIRING_FILE",
            format!("Không thể nạp file pairing: {e}"),
        )
    })?;

    Ok(TcpProvider {
        addr,
        scope_id: None,
        pairing_file,
        label: "IPA Auto Sign".to_string(),
    })
}

pub async fn check_device_connection(data_dir: &Path, vpn_ip: &str) -> DeviceStatus {
    let provider = match build_tcp_provider(data_dir, vpn_ip) {
        Ok(p) => p,
        Err(err) => {
            return DeviceStatus {
                connected: false,
                device_name: None,
                udid: None,
                pairing_valid: err.code != Some("PAIRING_MISSING") && err.code != Some("INVALID_PAIRING_FILE"),
                error: Some(err.message),
                error_code: err.code.map(ToString::to_string),
            };
        }
    };

    let fut = async {
        let mut lockdown = LockdownClient::connect(&provider)
            .await
            .map_err(|e| format!("Không kết nối được lockdownd ({vpn_ip}:62078): {e}"))?;
        let pairing = provider
            .get_pairing_file()
            .await
            .map_err(|e| format!("Lỗi đọc pairing file: {e}"))?;
        lockdown
            .start_session(&pairing)
            .await
            .map_err(|e| format!("Pairing file không khớp thiết bị hoặc bị từ chối: {e}"))?;
        let name = lockdown
            .get_value(Some("DeviceName"), None)
            .await
            .ok()
            .and_then(|v| v.as_string().map(ToString::to_string));
        let udid = lockdown
            .get_value(Some("UniqueDeviceID"), None)
            .await
            .ok()
            .and_then(|v| v.as_string().map(ToString::to_string));
        Ok::<(Option<String>, Option<String>), String>((name, udid))
    };

    match tokio::time::timeout(CONNECT_TIMEOUT, fut).await {
        Ok(Ok((device_name, udid))) => DeviceStatus {
            connected: true,
            device_name,
            udid,
            pairing_valid: true,
            error: None,
            error_code: None,
        },
        Ok(Err(msg)) => DeviceStatus {
            connected: false,
            device_name: None,
            udid: None,
            pairing_valid: true,
            error: Some(format!(
                "{msg}. Hãy kiểm tra đã bật StosVPN / LocalDevVPN chưa."
            )),
            error_code: Some("VPN_UNREACHABLE".to_string()),
        },
        Err(_) => DeviceStatus {
            connected: false,
            device_name: None,
            udid: None,
            pairing_valid: true,
            error: Some(
                "Hết thời gian kết nối Loopback VPN (10.7.0.1). Vui lòng bật StosVPN / LocalDevVPN rồi thử lại."
                    .to_string(),
            ),
            error_code: Some("VPN_TIMEOUT".to_string()),
        },
    }
}

pub async fn sync_expirations_from_device(
    data_dir: &Path,
    vpn_ip: &str,
) -> Result<Vec<TrackedApp>, CoreError> {
    let layout = StorageLayout::new(data_dir).map_err(CoreError::new)?;
    let provider = build_tcp_provider(data_dir, vpn_ip)?;
    // Keep heartbeat alive while MisagentClient queries profiles over TCP Loopback VPN.
    let _heartbeat = start_heartbeat(&provider).await?;

    let raw_profiles = tokio::time::timeout(Duration::from_secs(10), async {
        let mut misagent = MisagentClient::connect(&provider)
            .await
            .map_err(|e| {
                CoreError::with_code(
                    "VPN_UNREACHABLE",
                    format!(
                        "Không kết nối được misagent qua VPN ({}). Hãy bật StosVPN / LocalDevVPN.",
                        format_idevice_error(&e)
                    ),
                )
            })?;
        misagent
            .copy_all()
            .await
            .map_err(|e| {
                CoreError::new(format!(
                    "Không đọc được provisioning profiles từ thiết bị: {}",
                    format_idevice_error(&e)
                ))
            })
    })
    .await
    .map_err(|_| {
        CoreError::with_code(
            "VPN_TIMEOUT",
            "Hết thời gian đồng bộ từ thiết bị. Hãy kiểm tra kết nối Loopback VPN.",
        )
    })??;

    let parsed: Vec<_> = raw_profiles
        .into_iter()
        .filter_map(|raw| parse_mobileprovision(&raw).ok())
        .collect();

    let mut apps = layout.load_apps().map_err(CoreError::new)?;
    for app in apps.iter_mut() {
        let matching = parsed
            .iter()
            .filter(|p| {
                p.bundle_id_suffix == app.signed_bundle_id
                    || p.bundle_id_suffix == app.original_bundle_id
            })
            .max_by_key(|p| p.expires_at_epoch);

        if let Some(profile) = matching {
            app.signed_at_epoch = profile.created_at_epoch;
            app.expires_at_epoch = profile.expires_at_epoch;
            app.profile_uuid = Some(profile.uuid.clone());
            app.last_error = None;
        }
    }

    apps.sort_by_key(|a| (!a.is_self_app, a.expires_at_epoch));
    layout.save_apps(&apps).map_err(CoreError::new)?;
    Ok(apps)
}
