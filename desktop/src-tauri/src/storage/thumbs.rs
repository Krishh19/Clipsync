use image::ImageReader;
use std::fs;
use std::io::Cursor;
use std::path::{Path, PathBuf};

const THUMB_MAX_DIM: u32 = 160;
const MAX_SOURCE_BYTES_FOR_THUMB: u64 = 50 * 1024 * 1024; // Safety guard against pathological files

pub fn thumbs_dir() -> PathBuf {
    crate::config::app_data_dir().join("thumbs")
}

pub fn thumb_path_for(item_id: &str) -> PathBuf {
    let safe_id: String = item_id
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '-' || *c == '_')
        .collect();
    thumbs_dir().join(format!("{safe_id}.jpg"))
}

/// Returns a tiny (~4–15 KB) cached JPEG thumbnail as a data URI.
/// Generates the thumbnail lazily on disk if missing so full-size images are never pushed to the WebView.
pub fn get_or_create_thumbnail_data_uri(item_id: &str, source_path: &Path) -> Result<String, String> {
    let cache_dir = thumbs_dir();
    let _ = fs::create_dir_all(&cache_dir);
    let cache_path = thumb_path_for(item_id);

    let jpeg_bytes = if cache_path.exists() {
        fs::read(&cache_path).map_err(|e| e.to_string())?
    } else {
        if !source_path.exists() {
            return Err("Source image not found".to_string());
        }
        let meta = fs::metadata(source_path).map_err(|e| e.to_string())?;
        if meta.len() > MAX_SOURCE_BYTES_FOR_THUMB {
            return Err("Source image too large for thumbnail preview".to_string());
        }

        let reader = ImageReader::open(source_path)
            .map_err(|e| e.to_string())?
            .with_guessed_format()
            .map_err(|e| e.to_string())?;
        let img = reader.decode().map_err(|e| e.to_string())?;
        let thumb = img.thumbnail(THUMB_MAX_DIM, THUMB_MAX_DIM);

        let mut buf = Cursor::new(Vec::with_capacity(8192));
        thumb
            .write_to(&mut buf, image::ImageFormat::Jpeg)
            .map_err(|e| e.to_string())?;
        let bytes = buf.into_inner();
        let _ = fs::write(&cache_path, &bytes);
        bytes
    };

    use base64::Engine;
    let b64 = base64::engine::general_purpose::STANDARD.encode(&jpeg_bytes);
    Ok(format!("data:image/jpeg;base64,{b64}"))
}

pub fn remove_thumbnail(item_id: &str) {
    let path = thumb_path_for(item_id);
    let _ = fs::remove_file(path);
}

pub fn clear_all_thumbnails() {
    let dir = thumbs_dir();
    if let Ok(entries) = fs::read_dir(&dir) {
        for entry in entries.flatten() {
            let _ = fs::remove_file(entry.path());
        }
    }
}
