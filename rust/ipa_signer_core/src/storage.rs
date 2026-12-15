use std::path::{Path, PathBuf};

use crate::models::TrackedApp;

const REGISTRY_FILE: &str = "tracked_apps.json";
const PAIRING_FILE_NAME: &str = "pairing.mobiledevicepairing";

pub struct StorageLayout {
    root: PathBuf,
}

impl StorageLayout {
    pub fn new(data_dir: impl AsRef<Path>) -> Result<Self, String> {
        let root = data_dir.as_ref().to_path_buf();
        std::fs::create_dir_all(&root).map_err(|e| format!("Không thể tạo thư mục dữ liệu: {e}"))?;
        Ok(Self { root })
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub fn registry_path(&self) -> PathBuf {
        self.root.join(REGISTRY_FILE)
    }

    pub fn ipas_dir(&self) -> PathBuf {
        self.root.join("ipas")
    }

    pub fn icons_dir(&self) -> PathBuf {
        self.root.join("icons")
    }

    pub fn isideload_store_dir(&self) -> PathBuf {
        self.root.join("isideload_store")
    }

    pub fn pairing_file_path(&self) -> PathBuf {
        self.root.join(PAIRING_FILE_NAME)
    }

    pub fn resolve_ipa_path(&self, app_id: &str, stored_path: &str) -> Option<PathBuf> {
        let canonical = self.ipas_dir().join(format!("{app_id}.ipa"));
        if canonical.exists() {
            return Some(canonical);
        }
        if !stored_path.is_empty() && Path::new(stored_path).exists() {
            return Some(PathBuf::from(stored_path));
        }
        None
    }

    pub fn resolve_icon_path(&self, app_id: &str, stored_path: Option<&str>) -> Option<String> {
        let canonical = self.icons_dir().join(format!("{app_id}.png"));
        if canonical.exists() {
            return Some(canonical.to_string_lossy().to_string());
        }
        if let Some(path) = stored_path {
            if !path.is_empty() && Path::new(path).exists() {
                return Some(path.to_string());
            }
        }
        None
    }

    pub fn load_apps(&self) -> Result<Vec<TrackedApp>, String> {
        let path = self.registry_path();
        if !path.exists() {
            return Ok(Vec::new());
        }
        let data = std::fs::read_to_string(&path)
            .map_err(|e| format!("Không thể đọc danh sách ứng dụng: {e}"))?;
        if data.trim().is_empty() {
            return Ok(Vec::new());
        }
        let mut apps: Vec<TrackedApp> = serde_json::from_str(&data)
            .map_err(|e| format!("Dữ liệu tracked_apps.json bị lỗi: {e}"))?;
        for app in &mut apps {
            if let Some(resolved) = self.resolve_ipa_path(&app.id, &app.ipa_path) {
                app.ipa_path = resolved.to_string_lossy().to_string();
            }
            if let Some(resolved) = self.resolve_icon_path(&app.id, app.icon_path.as_deref()) {
                app.icon_path = Some(resolved);
            }
        }
        Ok(apps)
    }

    pub fn save_apps(&self, apps: &[TrackedApp]) -> Result<(), String> {
        let path = self.registry_path();
        let tmp_path = self.root.join("tracked_apps.json.tmp");
        let payload = serde_json::to_string_pretty(apps)
            .map_err(|e| format!("Không thể serialize danh sách ứng dụng: {e}"))?;
        std::fs::write(&tmp_path, payload)
            .map_err(|e| format!("Lỗi ghi file tạm tracked_apps: {e}"))?;
        std::fs::rename(&tmp_path, &path)
            .map_err(|e| format!("Lỗi lưu tracked_apps.json: {e}"))?;
        Ok(())
    }

    pub fn upsert_app(&self, app: TrackedApp) -> Result<Vec<TrackedApp>, String> {
        let mut apps = self.load_apps()?;
        if let Some(pos) = apps
            .iter()
            .position(|existing| existing.id == app.id || existing.original_bundle_id == app.original_bundle_id)
        {
            apps[pos] = app;
        } else {
            apps.push(app);
        }
        apps.sort_by_key(|a| (!a.is_self_app, a.expires_at_epoch));
        self.save_apps(&apps)?;
        Ok(apps)
    }

    pub fn set_auto_refresh(&self, app_id: &str, enabled: bool) -> Result<Vec<TrackedApp>, String> {
        let mut apps = self.load_apps()?;
        let Some(target) = apps.iter_mut().find(|a| a.id == app_id) else {
            return Err(format!("Không tìm thấy ứng dụng với ID {app_id}"));
        };
        target.auto_refresh_enabled = enabled;
        self.save_apps(&apps)?;
        Ok(apps)
    }

    pub fn set_app_error(&self, app_id: &str, error: Option<String>) -> Result<(), String> {
        let mut apps = self.load_apps()?;
        if let Some(target) = apps.iter_mut().find(|a| a.id == app_id) {
            target.last_error = error;
            self.save_apps(&apps)?;
        }
        Ok(())
    }

    pub fn remove_app(&self, app_id: &str) -> Result<Vec<TrackedApp>, String> {
        let mut apps = self.load_apps()?;
        if let Some(pos) = apps.iter().position(|a| a.id == app_id) {
            if apps[pos].is_self_app {
                return Err("Không thể xoá chính ứng dụng IPA Auto Sign khỏi danh sách theo dõi.".to_string());
            }
            let removed = apps.remove(pos);
            let _ = std::fs::remove_file(&removed.ipa_path);
            if let Some(icon) = removed.icon_path {
                let _ = std::fs::remove_file(icon);
            }
            self.save_apps(&apps)?;
        }
        Ok(apps)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn registry_upserts_deduplicates_toggles_and_removes() {
        let dir = std::env::temp_dir().join(format!("reg_test_{}", uuid::Uuid::new_v4()));
        let layout = StorageLayout::new(&dir).unwrap();
        std::fs::create_dir_all(layout.ipas_dir()).unwrap();

        let ipa_file = layout.ipas_dir().join("app1.ipa");
        std::fs::write(&ipa_file, b"ipa").unwrap();

        let app1 = TrackedApp {
            id: "id-1".into(),
            name: "App One".into(),
            original_bundle_id: "com.example.one".into(),
            signed_bundle_id: "com.example.one.TEAM".into(),
            version: "1.0".into(),
            ipa_path: ipa_file.to_string_lossy().into(),
            icon_path: None,
            signed_at_epoch: 100,
            expires_at_epoch: 700,
            team_id: "TEAM".into(),
            profile_uuid: None,
            auto_refresh_enabled: true,
            is_self_app: false,
            last_error: None,
        };

        let list = layout.upsert_app(app1.clone()).unwrap();
        assert_eq!(list.len(), 1);

        let mut updated = app1.clone();
        updated.version = "1.1".into();
        let list = layout.upsert_app(updated).unwrap();
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].version, "1.1");

        let list = layout.set_auto_refresh("id-1", false).unwrap();
        assert!(!list[0].auto_refresh_enabled);

        let list = layout.remove_app("id-1").unwrap();
        assert!(list.is_empty());
        assert!(!ipa_file.exists());

        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn load_apps_heals_stale_container_uuid_paths() {
        let dir = std::env::temp_dir().join(format!("heal_test_{}", uuid::Uuid::new_v4()));
        let layout = StorageLayout::new(&dir).unwrap();
        std::fs::create_dir_all(layout.ipas_dir()).unwrap();
        std::fs::create_dir_all(layout.icons_dir()).unwrap();

        let current_ipa = layout.ipas_dir().join("app-heal.ipa");
        let current_icon = layout.icons_dir().join("app-heal.png");
        std::fs::write(&current_ipa, b"ipa-bytes").unwrap();
        std::fs::write(&current_icon, b"png-bytes").unwrap();

        let stale_app = TrackedApp {
            id: "app-heal".into(),
            name: "Healed App".into(),
            original_bundle_id: "com.example.heal".into(),
            signed_bundle_id: "com.example.heal.TEAM".into(),
            version: "1.0".into(),
            ipa_path: "/var/mobile/Containers/Data/Application/OLD-UUID/Library/Application Support/ipa_auto_sign/ipas/app-heal.ipa".into(),
            icon_path: Some("/var/mobile/Containers/Data/Application/OLD-UUID/Library/Application Support/ipa_auto_sign/icons/app-heal.png".into()),
            signed_at_epoch: 100,
            expires_at_epoch: 700,
            team_id: "TEAM".into(),
            profile_uuid: None,
            auto_refresh_enabled: true,
            is_self_app: false,
            last_error: None,
        };
        layout.save_apps(&[stale_app]).unwrap();

        let loaded = layout.load_apps().unwrap();
        assert_eq!(loaded.len(), 1);
        assert_eq!(loaded[0].ipa_path, current_ipa.to_string_lossy());
        assert_eq!(
            loaded[0].icon_path.as_deref(),
            Some(current_icon.to_string_lossy().as_ref())
        );

        std::fs::remove_dir_all(&dir).unwrap();
    }
}
