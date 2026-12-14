use crate::models::AppConfig;
use crate::paths;
use std::fs;
use std::io::ErrorKind;

fn config_path() -> std::path::PathBuf {
    paths::config_dir().join("config.json")
}

fn backup_corrupt_config(raw: &[u8]) {
    let bak_path = paths::config_dir().join("config.json.bak");
    let _ = paths::atomic_write(&bak_path, raw, true);
}

pub fn load() -> AppConfig {
    let path = config_path();
    match fs::read(&path) {
        Ok(data) => match serde_json::from_slice::<AppConfig>(&data) {
            Ok(cfg) => cfg,
            Err(_) => {
                // 配置损坏时先留存 .bak 备份,绝不静默写默认配置覆盖用户中转/代理配置。
                backup_corrupt_config(&data);
                AppConfig::default()
            }
        },
        Err(err) if err.kind() == ErrorKind::NotFound => {
            let def = AppConfig::default();
            let _ = save(&def);
            def
        }
        Err(_) => {
            // 权限错误/临时 IO 失败等情况同样不覆盖磁盘配置。
            AppConfig::default()
        }
    }
}

pub fn save(cfg: &AppConfig) -> std::io::Result<()> {
    let data = serde_json::to_vec_pretty(cfg)
        .map_err(|e| std::io::Error::new(ErrorKind::InvalidData, e))?;
    paths::atomic_write(&config_path(), &data, true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serial_test::serial;

    #[test]
    #[serial]
    fn load_writes_default_when_missing_then_roundtrips() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let c = load();
        assert_eq!(c.services.len(), 3);
        assert!(c.display.show_routing_card);
        assert!(!c.routing_card_collapsed);
        assert!(crate::paths::config_dir().join("config.json").exists());

        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(crate::paths::config_dir().join("config.json"))
                .unwrap()
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }

        let mut next = c.clone();
        next.refresh_seconds = 120;
        next.display.show_routing_card = false;
        next.routing_card_collapsed = true;
        save(&next).unwrap();
        let reloaded = load();
        assert_eq!(reloaded.refresh_seconds, 120);
        assert!(!reloaded.display.show_routing_card);
        assert!(reloaded.routing_card_collapsed);
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }

    #[test]
    #[serial]
    fn load_corrupt_config_creates_bak_and_preserves_original_file() {
        let dir = tempfile::tempdir().unwrap();
        std::env::set_var("USAGE_DASHBOARD_HOME", dir.path());
        let cfg_dir = crate::paths::config_dir();
        fs::create_dir_all(&cfg_dir).unwrap();
        let corrupt = b"{ invalid json \"relay\": {\"url\":\"http://100.64.0.1:8787\"} ";
        fs::write(cfg_dir.join("config.json"), corrupt).unwrap();

        let loaded = load();
        assert_eq!(loaded.refresh_seconds, 300);
        // 原文件不得被默认配置覆盖清空
        assert_eq!(fs::read(cfg_dir.join("config.json")).unwrap(), corrupt);
        // 已生成 .bak 备份
        assert_eq!(fs::read(cfg_dir.join("config.json.bak")).unwrap(), corrupt);
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }
}
