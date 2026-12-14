use std::fs::{self, OpenOptions};
use std::io::Write;
#[cfg(unix)]
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;

static ATOMIC_TMP_COUNTER: AtomicU64 = AtomicU64::new(0);

// 原子写入文件:先写同目录临时文件(Unix 可选 0o600 权限),sync 后 rename 覆盖目标。
// 避免并发写或掉电留下半截文件,并防止凭据/配置落盘窗口期暴露给同机其他用户。
pub fn atomic_write(path: &Path, data: &[u8], secret: bool) -> std::io::Result<()> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent)?;
    }
    let seq = ATOMIC_TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let pid = std::process::id();
    let base_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("file");
    let tmp_path = path.with_file_name(format!(".{base_name}.tmp.{pid}.{seq}"));

    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    if secret {
        opts.mode(0o600);
    }

    let write_res = (|| -> std::io::Result<()> {
        let mut file = opts.open(&tmp_path)?;
        file.write_all(data)?;
        file.sync_all()?;
        drop(file);
        #[cfg(unix)]
        if secret {
            fs::set_permissions(&tmp_path, fs::Permissions::from_mode(0o600))?;
        }
        fs::rename(&tmp_path, path)?;
        Ok(())
    })();

    if write_res.is_err() {
        let _ = fs::remove_file(&tmp_path);
    }
    write_res
}

// 移动端在 setup() 里注入的可写沙盒根目录(Tauri app_config_dir)。
// 桌面端不设置,继续走 dirs::*(并能读 ~/.claude 等真实凭证)。
static BASE_DIR: OnceLock<PathBuf> = OnceLock::new();

// 移动端 dirs::config_dir() 会落到 /.config 这类只读路径(写入报 EROFS)。
// setup() 解析出 app 沙盒目录后调用本函数注入,之后所有路径都改用它。
// 仅 #[cfg(mobile)] 的 setup 调用它,桌面端构建里是 dead code,显式 allow。
#[cfg_attr(not(mobile), allow(dead_code))]
pub fn set_base_dir(p: PathBuf) {
    let _ = BASE_DIR.set(p);
}

// 根目录优先级:运行期注入(移动端沙盒) > 环境变量覆盖(测试/桌面调试) > 无。
fn root_override() -> Option<PathBuf> {
    if let Some(p) = BASE_DIR.get() {
        return Some(p.clone());
    }
    std::env::var_os("USAGE_DASHBOARD_HOME").map(PathBuf::from)
}

pub fn config_dir() -> PathBuf {
    if let Some(r) = root_override() { return r.join("usage-bar"); }
    dirs::config_dir().unwrap_or_else(|| PathBuf::from(".")).join("usage-bar")
}

pub fn cache_dir() -> PathBuf {
    if let Some(r) = root_override() { return r.join("usage-dashboard"); }
    dirs::cache_dir().unwrap_or_else(|| PathBuf::from(".")).join("usage-dashboard")
}

pub fn home_dir() -> Option<PathBuf> {
    if let Some(r) = root_override() { return Some(r); }
    dirs::home_dir()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serial_test::serial;

    #[test]
    #[serial]
    fn config_dir_under_override_root() {
        std::env::set_var("USAGE_DASHBOARD_HOME", "C:\\tmp\\udtest");
        assert!(config_dir().ends_with("usage-bar"));
        assert!(cache_dir().ends_with("usage-dashboard"));
        std::env::remove_var("USAGE_DASHBOARD_HOME");
    }
}
