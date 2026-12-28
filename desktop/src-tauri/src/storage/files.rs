use std::path::{Path, PathBuf};
use std::fs;
use std::io::Result as IoResult;
use super::sanitize::sanitize_filename;

pub struct FileManager {
    pub base_dir: PathBuf,
}

impl FileManager {
    pub fn new<P: AsRef<Path>>(base_dir: P) -> Self {
        Self {
            base_dir: base_dir.as_ref().to_path_buf(),
        }
    }

    pub fn ensure_dirs(&self) -> IoResult<()> {
        fs::create_dir_all(&self.base_dir)?;
        fs::create_dir_all(self.partial_dir())?;
        Ok(())
    }

    pub fn partial_dir(&self) -> PathBuf {
        self.base_dir.join(".partial")
    }

    pub fn get_unique_path(&self, original_name: &str) -> PathBuf {
        let clean_name = sanitize_filename(original_name);
        let target_path = self.base_dir.join(&clean_name);

        if !target_path.exists() {
            return target_path;
        }

        let stem = Path::new(&clean_name)
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("file");
        let ext = Path::new(&clean_name)
            .extension()
            .and_then(|s| s.to_str());

        let mut index = 1;
        loop {
            let candidate_name = match ext {
                Some(e) => format!("{stem} ({index}).{e}"),
                None => format!("{stem} ({index})"),
            };
            let candidate_path = self.base_dir.join(candidate_name);
            if !candidate_path.exists() {
                return candidate_path;
            }
            index += 1;
        }
    }

    /// Removes abandoned `.partial` upload files older than `max_age`.
    pub fn cleanup_stale_partials(&self, max_age: std::time::Duration) -> usize {
        let partial_dir = self.partial_dir();
        let Ok(entries) = fs::read_dir(&partial_dir) else {
            return 0;
        };
        let mut removed = 0usize;
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.is_file() {
                continue;
            }
            let is_stale = fs::metadata(&path)
                .and_then(|m| m.modified())
                .ok()
                .and_then(|t| t.elapsed().ok())
                .map(|age| age > max_age)
                .unwrap_or(false);
            if is_stale && fs::remove_file(&path).is_ok() {
                removed += 1;
            }
        }
        removed
    }

    /// Returns free disk space in bytes on the volume containing `base_dir`, if supported.
    pub fn available_disk_bytes(&self) -> Option<u64> {
        let _ = fs::create_dir_all(&self.base_dir);
        available_disk_bytes_for(&self.base_dir)
    }
}

#[cfg(target_os = "windows")]
fn available_disk_bytes_for(path: &Path) -> Option<u64> {
    use std::os::windows::ffi::OsStrExt;
    #[link(name = "KERNEL32")]
    extern "system" {
        fn GetDiskFreeSpaceExW(
            lp_directory_name: *const u16,
            lp_free_bytes_available_to_caller: *mut u64,
            lp_total_number_of_bytes: *mut u64,
            lp_total_number_of_free_bytes: *mut u64,
        ) -> i32;
    }

    let wide: Vec<u16> = path.as_os_str().encode_wide().chain(Some(0)).collect();
    let mut free_available: u64 = 0;
    let mut total: u64 = 0;
    let mut total_free: u64 = 0;
    // SAFETY: wide is NUL-terminated UTF-16 and output pointers are valid stack locals.
    let ok = unsafe {
        GetDiskFreeSpaceExW(wide.as_ptr(), &mut free_available, &mut total, &mut total_free)
    };
    if ok != 0 {
        Some(free_available)
    } else {
        None
    }
}

#[cfg(not(target_os = "windows"))]
fn available_disk_bytes_for(_path: &Path) -> Option<u64> {
    None
}
