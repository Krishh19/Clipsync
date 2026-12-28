use axum::body::Body;
use axum::http::HeaderMap;
use axum::response::IntoResponse;
use axum::Json;
use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::path::PathBuf;
use std::sync::Arc;
use std::time::{Instant, SystemTime, UNIX_EPOCH};
use tokio::fs::{self as tokio_fs, File, OpenOptions};
use tokio::io::{AsyncReadExt, AsyncSeekExt, AsyncWriteExt, BufReader, BufWriter, SeekFrom};
use uuid::Uuid;

use crate::server::auth::hex;
use crate::server::errors::ApiError;
use crate::state::{AppState, TransferProgressEvent, UploadSession};
use crate::storage::ItemRow;

/// 256 KB buffered I/O keeps syscall overhead low and peak RAM minimal even for 400 MB files.
pub const IO_BUFFER_BYTES: usize = 256 * 1024;
/// 4 MB chunk size for resumable chunked uploads.
pub const DEFAULT_CHUNK_SIZE: u64 = 4 * 1024 * 1024;
/// 32 MB free-space headroom required above incoming file size.
const DISK_HEADROOM_BYTES: u64 = 32 * 1024 * 1024;

#[derive(Serialize)]
pub struct FileUploadResponse {
    pub id: String,
    pub name: String,
    pub size: u64,
    pub kind: String,
}

#[derive(Deserialize)]
pub struct UploadInitRequest {
    pub file_name: String,
    pub total_size: u64,
    pub mime: Option<String>,
    pub client_id: Option<String>,
    pub sha256: Option<String>,
}

#[derive(Serialize)]
pub struct UploadInitResponse {
    pub upload_id: String,
    pub chunk_size: u64,
    pub received_bytes: u64,
    pub total_size: u64,
    pub max_size: u64,
}

#[derive(Serialize)]
pub struct UploadStatusResponse {
    pub upload_id: String,
    pub received_bytes: u64,
    pub total_size: u64,
}

#[derive(Serialize)]
pub struct UploadChunkResponse {
    pub upload_id: String,
    pub received_bytes: u64,
    pub total_size: u64,
}

fn check_disk_space(state: &AppState, needed_bytes: u64) -> Result<(), ApiError> {
    if let Some(available) = state.file_manager.available_disk_bytes() {
        let required = needed_bytes.saturating_add(DISK_HEADROOM_BYTES);
        if available < required {
            return Err(ApiError::InsufficientStorage(format!(
                "Insufficient disk space: {} MB available, {} MB required",
                available / (1024 * 1024),
                required / (1024 * 1024)
            )));
        }
    }
    Ok(())
}

async fn finalize_received_file(
    state: Arc<AppState>,
    file_id: String,
    partial_path: PathBuf,
    raw_name: String,
    content_type: String,
    total_bytes: u64,
    device_id: Option<String>,
) -> Result<FileUploadResponse, ApiError> {
    let final_path = state.file_manager.get_unique_path(&raw_name);
    if let Err(e) = tokio_fs::rename(&partial_path, &final_path).await {
        let _ = tokio_fs::remove_file(&partial_path).await;
        return Err(ApiError::Internal(e.to_string()));
    }

    let kind = classify_media(&content_type, &final_path);
    let final_filename = final_path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("file")
        .to_string();

    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);

    let item = ItemRow {
        id: file_id.clone(),
        direction: "in".to_string(),
        kind: kind.clone(),
        device_id,
        text: None,
        file_path: Some(final_path.to_string_lossy().to_string()),
        file_name: Some(final_filename.clone()),
        mime: Some(content_type),
        size: Some(total_bytes as i64),
        created_at: now,
    };

    let _ = state.database.insert_item(&item);

    // Emit completion progress + history update immediately (no polling!)
    state.emit_event(
        "clipsync://transfer-progress",
        TransferProgressEvent {
            id: file_id.clone(),
            file_name: final_filename.clone(),
            direction: "in",
            bytes: total_bytes,
            total_bytes,
            done: true,
        },
    );
    state.emit_event(
        "clipsync://item-received",
        serde_json::json!({
            "id": file_id,
            "kind": kind,
            "preview": final_filename,
        }),
    );
    state.emit_history_changed();

    // Apply auto-copy & generate cached thumbnail off the Tokio async executor
    let (copy_images, copy_videos) = {
        let cfg = state.config.read().await;
        (cfg.copy_images, cfg.copy_videos_as_files)
    };

    let bg_state = state.clone();
    let bg_path = final_path.clone();
    let bg_kind = kind.clone();
    let bg_id = file_id.clone();
    tokio::task::spawn_blocking(move || {
        if bg_kind == "image" {
            let _ = crate::storage::thumbs::get_or_create_thumbnail_data_uri(&bg_id, &bg_path);
            if copy_images {
                bg_state.clipboard_writer.write_image(&bg_path);
            }
        } else if bg_kind == "video" && copy_videos {
            if let Some(path_str) = bg_path.to_str() {
                bg_state.clipboard_writer.write_file_list(&[path_str]);
            }
        }
    });

    Ok(FileUploadResponse {
        id: file_id,
        name: final_filename,
        size: total_bytes,
        kind,
    })
}

/// Legacy single-request streaming upload (kept for compatibility and small files <= 4 MB).
pub async fn handle_file_upload(
    headers: HeaderMap,
    state: Arc<AppState>,
    body: Body,
    device_id: Option<String>,
) -> Result<impl IntoResponse, ApiError> {
    let max_bytes = {
        let cfg = state.config.read().await;
        cfg.max_file_size_mb * 1024 * 1024
    };

    let content_length = match headers
        .get(axum::http::header::CONTENT_LENGTH)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.parse::<u64>().ok())
    {
        Some(len) => len,
        None => {
            return Err(ApiError::TooLarge("Content-Length header is missing or invalid".to_string()));
        }
    };

    if content_length > max_bytes {
        return Err(ApiError::TooLarge(format!(
            "File size {content_length} exceeds limit of {max_bytes} bytes"
        )));
    }

    check_disk_space(&state, content_length)?;

    let raw_name = headers
        .get("x-file-name")
        .and_then(|v| v.to_str().ok())
        .map(urlencoding_decode)
        .unwrap_or_else(|| "unnamed_file".to_string());

    let client_id = headers
        .get("x-client-id")
        .and_then(|v| v.to_str().ok())
        .map(|s| s.to_string())
        .or(device_id);

    let content_type = headers
        .get(axum::http::header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("application/octet-stream")
        .to_string();

    let file_id = Uuid::new_v4().to_string();
    let partial_path = state.file_manager.partial_dir().join(&file_id);

    state
        .file_manager
        .ensure_dirs()
        .map_err(|e| ApiError::Internal(e.to_string()))?;

    let partial_file = File::create(&partial_path)
        .await
        .map_err(|e| ApiError::Internal(e.to_string()))?;
    let mut writer = BufWriter::with_capacity(IO_BUFFER_BYTES, partial_file);

    let mut stream = body.into_data_stream();
    let mut total_bytes = 0u64;
    let mut last_emit = Instant::now();

    while let Some(chunk_result) = stream.next().await {
        let chunk = match chunk_result {
            Ok(c) => c,
            Err(e) => {
                drop(writer);
                let _ = tokio_fs::remove_file(&partial_path).await;
                return Err(ApiError::BadRequest(e.to_string()));
            }
        };

        total_bytes += chunk.len() as u64;
        if total_bytes > max_bytes {
            drop(writer);
            let _ = tokio_fs::remove_file(&partial_path).await;
            return Err(ApiError::TooLarge("File exceeded maximum size limit".to_string()));
        }

        if let Err(e) = writer.write_all(&chunk).await {
            drop(writer);
            let _ = tokio_fs::remove_file(&partial_path).await;
            return Err(ApiError::Internal(e.to_string()));
        }

        if content_length > 1024 * 1024 && last_emit.elapsed().as_millis() >= 150 {
            last_emit = Instant::now();
            state.emit_event(
                "clipsync://transfer-progress",
                TransferProgressEvent {
                    id: file_id.clone(),
                    file_name: raw_name.clone(),
                    direction: "in",
                    bytes: total_bytes,
                    total_bytes: content_length,
                    done: false,
                },
            );
        }
    }

    if let Err(e) = writer.flush().await {
        drop(writer);
        let _ = tokio_fs::remove_file(&partial_path).await;
        return Err(ApiError::Internal(e.to_string()));
    }
    drop(writer);

    let resp = finalize_received_file(
        state,
        file_id,
        partial_path,
        raw_name,
        content_type,
        total_bytes,
        client_id,
    )
    .await?;

    Ok((axum::http::StatusCode::CREATED, Json(resp)))
}

/// POST /api/v1/upload/init — Starts or resumes a chunked upload session (supports up to 400+ MB with minimal RAM).
pub async fn handle_upload_init(
    state: Arc<AppState>,
    device_id: String,
    req: UploadInitRequest,
) -> Result<Json<UploadInitResponse>, ApiError> {
    let max_bytes = {
        let cfg = state.config.read().await;
        cfg.max_file_size_mb * 1024 * 1024
    };

    if req.total_size > max_bytes {
        return Err(ApiError::TooLarge(format!(
            "File size {} exceeds limit of {} bytes",
            req.total_size, max_bytes
        )));
    }

    // Resume existing upload session if client_id matches
    if let Some(ref cid) = req.client_id {
        let existing = {
            let sessions = state.upload_sessions.read().await;
            sessions
                .values()
                .find(|s| s.client_id.as_deref() == Some(cid.as_str()) && s.total_size == req.total_size)
                .cloned()
        };
        if let Some(session) = existing {
            if session.partial_path.exists() {
                return Ok(Json(UploadInitResponse {
                    upload_id: session.id,
                    chunk_size: DEFAULT_CHUNK_SIZE,
                    received_bytes: session.received_bytes,
                    total_size: session.total_size,
                    max_size: max_bytes,
                }));
            }
        }
    }

    check_disk_space(&state, req.total_size)?;

    state
        .file_manager
        .ensure_dirs()
        .map_err(|e| ApiError::Internal(e.to_string()))?;

    let upload_id = Uuid::new_v4().to_string();
    let partial_path = state.file_manager.partial_dir().join(format!("{upload_id}.chunked"));

    // Create empty file immediately so offset tracking stays consistent with disk
    let f = File::create(&partial_path)
        .await
        .map_err(|e| ApiError::Internal(e.to_string()))?;
    drop(f);

    let now = Instant::now();
    let session = UploadSession {
        id: upload_id.clone(),
        file_name: req.file_name,
        partial_path,
        mime: req.mime.unwrap_or_else(|| "application/octet-stream".to_string()),
        total_size: req.total_size,
        received_bytes: 0,
        client_id: req.client_id,
        device_id: Some(device_id),
        expected_sha256: req.sha256.map(|s| s.trim().to_lowercase()),
        created_at: now,
        updated_at: now,
    };

    {
        let mut sessions = state.upload_sessions.write().await;
        sessions.insert(upload_id.clone(), session);
    }

    Ok(Json(UploadInitResponse {
        upload_id,
        chunk_size: DEFAULT_CHUNK_SIZE,
        received_bytes: 0,
        total_size: req.total_size,
        max_size: max_bytes,
    }))
}

/// GET /api/v1/upload/:id/status — Reports exact byte offset stored on disk for resume.
pub async fn handle_upload_status(
    state: Arc<AppState>,
    upload_id: String,
) -> Result<Json<UploadStatusResponse>, ApiError> {
    let sessions = state.upload_sessions.read().await;
    let session = sessions
        .get(&upload_id)
        .ok_or_else(|| ApiError::NotFound("Upload session not found or expired".to_string()))?;
    Ok(Json(UploadStatusResponse {
        upload_id: session.id.clone(),
        received_bytes: session.received_bytes,
        total_size: session.total_size,
    }))
}

/// PUT /api/v1/upload/:id?offset=<n> — Streams a chunk directly to disk with offset verification.
pub async fn handle_upload_chunk(
    state: Arc<AppState>,
    upload_id: String,
    offset: u64,
    body: Body,
) -> Result<Json<UploadChunkResponse>, ApiError> {
    let (partial_path, total_size, expected_offset, file_name) = {
        let sessions = state.upload_sessions.read().await;
        let session = sessions
            .get(&upload_id)
            .ok_or_else(|| ApiError::NotFound("Upload session not found or expired".to_string()))?;
        (
            session.partial_path.clone(),
            session.total_size,
            session.received_bytes,
            session.file_name.clone(),
        )
    };

    if offset != expected_offset {
        return Err(ApiError::Conflict {
            message: format!("Expected offset {expected_offset}, got {offset}"),
            received_bytes: expected_offset,
        });
    }

    let mut file = OpenOptions::new()
        .create(true)
        .write(true)
        .open(&partial_path)
        .await
        .map_err(|e| ApiError::Internal(e.to_string()))?;

    file.seek(SeekFrom::Start(offset))
        .await
        .map_err(|e| ApiError::Internal(e.to_string()))?;

    let mut writer = BufWriter::with_capacity(IO_BUFFER_BYTES, file);
    let mut stream = body.into_data_stream();
    let mut written = 0u64;
    let mut last_emit = Instant::now();

    while let Some(chunk_result) = stream.next().await {
        let chunk = chunk_result.map_err(|e| ApiError::BadRequest(e.to_string()))?;
        let next_total = offset.saturating_add(written).saturating_add(chunk.len() as u64);
        if next_total > total_size {
            return Err(ApiError::TooLarge(
                "Chunk exceeds declared total upload size".to_string(),
            ));
        }
        writer
            .write_all(&chunk)
            .await
            .map_err(|e| ApiError::Internal(e.to_string()))?;
        written += chunk.len() as u64;

        if last_emit.elapsed().as_millis() >= 150 {
            last_emit = Instant::now();
            state.emit_event(
                "clipsync://transfer-progress",
                TransferProgressEvent {
                    id: upload_id.clone(),
                    file_name: file_name.clone(),
                    direction: "in",
                    bytes: offset + written,
                    total_bytes: total_size,
                    done: false,
                },
            );
        }
    }

    writer
        .flush()
        .await
        .map_err(|e| ApiError::Internal(e.to_string()))?;
    drop(writer);

    let new_received = offset + written;
    {
        let mut sessions = state.upload_sessions.write().await;
        if let Some(session) = sessions.get_mut(&upload_id) {
            session.received_bytes = new_received;
            session.updated_at = Instant::now();
        }
    }

    state.emit_event(
        "clipsync://transfer-progress",
        TransferProgressEvent {
            id: upload_id.clone(),
            file_name,
            direction: "in",
            bytes: new_received,
            total_bytes: total_size,
            done: false,
        },
    );

    Ok(Json(UploadChunkResponse {
        upload_id,
        received_bytes: new_received,
        total_size,
    }))
}

/// POST /api/v1/upload/:id/complete — Verifies size (+ optional SHA-256) and commits the file atomically.
pub async fn handle_upload_complete(
    state: Arc<AppState>,
    upload_id: String,
) -> Result<impl IntoResponse, ApiError> {
    let session = {
        let mut sessions = state.upload_sessions.write().await;
        sessions
            .remove(&upload_id)
            .ok_or_else(|| ApiError::NotFound("Upload session not found or expired".to_string()))?
    };

    if session.received_bytes != session.total_size {
        // Put session back so client can finish uploading
        let received = session.received_bytes;
        let expected = session.total_size;
        state.upload_sessions.write().await.insert(upload_id, session);
        return Err(ApiError::Conflict {
            message: format!("Upload incomplete: {received} / {expected} bytes received"),
            received_bytes: received,
        });
    }

    // Stream-verify SHA-256 on disk if provided (never loads whole 400 MB into RAM)
    if let Some(ref expected_hex) = session.expected_sha256 {
        let actual_hex = compute_file_sha256(&session.partial_path).await?;
        if actual_hex != *expected_hex {
            let _ = tokio_fs::remove_file(&session.partial_path).await;
            return Err(ApiError::BadRequest(format!(
                "SHA-256 mismatch: expected {expected_hex}, got {actual_hex}"
            )));
        }
    }

    let resp = finalize_received_file(
        state,
        session.id,
        session.partial_path,
        session.file_name,
        session.mime,
        session.total_size,
        session.device_id,
    )
    .await?;

    Ok((axum::http::StatusCode::CREATED, Json(resp)))
}

/// DELETE /api/v1/upload/:id — Cancels upload session and frees partial disk file immediately.
pub async fn handle_upload_cancel(
    state: Arc<AppState>,
    upload_id: String,
) -> Result<axum::http::StatusCode, ApiError> {
    let removed = {
        let mut sessions = state.upload_sessions.write().await;
        sessions.remove(&upload_id)
    };
    if let Some(session) = removed {
        let _ = tokio_fs::remove_file(&session.partial_path).await;
    }
    Ok(axum::http::StatusCode::NO_CONTENT)
}

async fn compute_file_sha256(path: &PathBuf) -> Result<String, ApiError> {
    let file = File::open(path)
        .await
        .map_err(|e| ApiError::Internal(e.to_string()))?;
    let mut reader = BufReader::with_capacity(IO_BUFFER_BYTES, file);
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; IO_BUFFER_BYTES];
    loop {
        let n = reader
            .read(&mut buf)
            .await
            .map_err(|e| ApiError::Internal(e.to_string()))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hex::encode(hasher.finalize()))
}

fn classify_media(mime: &str, path: &PathBuf) -> String {
    if mime.starts_with("image/") {
        return "image".to_string();
    }
    if mime.starts_with("video/") {
        return "video".to_string();
    }

    if let Some(ext) = path.extension().and_then(|s| s.to_str()) {
        let ext_lower = ext.to_lowercase();
        match ext_lower.as_str() {
            "jpg" | "jpeg" | "png" | "gif" | "webp" | "bmp" => return "image".to_string(),
            "mp4" | "mov" | "mkv" | "webm" | "avi" => return "video".to_string(),
            _ => {}
        }
    }

    "file".to_string()
}

fn urlencoding_decode(val: &str) -> String {
    urlencoding_decode_str(val).unwrap_or_else(|| val.to_string())
}

fn urlencoding_decode_str(val: &str) -> Option<String> {
    let mut bytes = Vec::new();
    let mut chars = val.bytes();
    while let Some(b) = chars.next() {
        if b == b'%' {
            let h1 = chars.next()?;
            let h2 = chars.next()?;
            let pair = [h1, h2];
            let hex_str = std::str::from_utf8(&pair).ok()?;
            let byte = u8::from_str_radix(hex_str, 16).ok()?;
            bytes.push(byte);
        } else if b == b'+' {
            bytes.push(b' ');
        } else {
            bytes.push(b);
        }
    }
    String::from_utf8(bytes).ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::Bytes;
    use futures_util::stream;
    use crate::config::AppConfig;
    use crate::storage::Database;

    #[tokio::test]
    async fn test_streaming_byte_limit_and_cleanup_when_client_lies() {
        let temp_dir = std::env::temp_dir().join(format!("clipsync_stream_test_{}", Uuid::new_v4()));
        let _ = std::fs::create_dir_all(&temp_dir);

        let mut cfg = AppConfig::default();
        cfg.save_folder = temp_dir.to_string_lossy().to_string();
        cfg.max_file_size_mb = 1; // 1 MB limit

        let db = Database::new_in_memory().unwrap();
        let state = AppState::new(cfg, db);

        // Client header claims Content-Length is 500 bytes (within 1 MB limit)
        let mut headers = HeaderMap::new();
        headers.insert(axum::http::header::CONTENT_LENGTH, "500".parse().unwrap());
        headers.insert("x-file-name", "sneaky.bin".parse().unwrap());

        // But the stream actually yields 2 MB of data (two 1 MB chunks)
        let chunk1 = Bytes::from(vec![1u8; 1024 * 1024]);
        let chunk2 = Bytes::from(vec![2u8; 1024 * 1024]);
        let body_stream = stream::iter(vec![
            Ok::<Bytes, std::io::Error>(chunk1),
            Ok::<Bytes, std::io::Error>(chunk2),
        ]);
        let body = Body::from_stream(body_stream);

        let result = handle_file_upload(headers, state.clone(), body, None).await;
        assert!(matches!(result, Err(ApiError::TooLarge(_))));

        let partial_dir = state.file_manager.partial_dir();
        if partial_dir.exists() {
            let entries: Vec<_> = std::fs::read_dir(&partial_dir).unwrap().collect();
            assert_eq!(entries.len(), 0, "Partial directory should be empty");
        }

        let _ = std::fs::remove_dir_all(temp_dir);
    }

    #[tokio::test]
    async fn test_chunked_upload_resume_and_complete() {
        let temp_dir = std::env::temp_dir().join(format!("clipsync_chunk_test_{}", Uuid::new_v4()));
        let _ = std::fs::create_dir_all(&temp_dir);

        let mut cfg = AppConfig::default();
        cfg.save_folder = temp_dir.to_string_lossy().to_string();
        cfg.max_file_size_mb = 400;
        cfg.copy_images = false;
        cfg.copy_videos_as_files = false;

        let db = Database::new_in_memory().unwrap();
        let state = AppState::new(cfg, db);

        let data1 = b"Hello, ";
        let data2 = b"resumable 400MB-ready world!";
        let mut full = Vec::new();
        full.extend_from_slice(data1);
        full.extend_from_slice(data2);

        let mut hasher = Sha256::new();
        hasher.update(&full);
        let expected_sha = hex::encode(hasher.finalize());

        let init = handle_upload_init(
            state.clone(),
            "dev-1".to_string(),
            UploadInitRequest {
                file_name: "chunked_test.txt".to_string(),
                total_size: full.len() as u64,
                mime: Some("text/plain".to_string()),
                client_id: Some("cid-1".to_string()),
                sha256: Some(expected_sha),
            },
        )
        .await
        .unwrap();

        let upload_id = init.0.upload_id;
        assert_eq!(init.0.received_bytes, 0);

        // Send chunk 1
        let r1 = handle_upload_chunk(
            state.clone(),
            upload_id.clone(),
            0,
            Body::from(data1.to_vec()),
        )
        .await
        .unwrap();
        assert_eq!(r1.0.received_bytes, data1.len() as u64);

        // Simulate duplicate/wrong offset -> 409 Conflict with exact received_bytes
        let conflict = handle_upload_chunk(
            state.clone(),
            upload_id.clone(),
            0,
            Body::from(data1.to_vec()),
        )
        .await;
        assert!(matches!(conflict, Err(ApiError::Conflict { received_bytes: 7, .. })));

        // Re-init with same client_id returns existing session at offset 7
        let resume = handle_upload_init(
            state.clone(),
            "dev-1".to_string(),
            UploadInitRequest {
                file_name: "chunked_test.txt".to_string(),
                total_size: full.len() as u64,
                mime: Some("text/plain".to_string()),
                client_id: Some("cid-1".to_string()),
                sha256: None,
            },
        )
        .await
        .unwrap();
        assert_eq!(resume.0.upload_id, upload_id);
        assert_eq!(resume.0.received_bytes, data1.len() as u64);

        // Send chunk 2 at resumed offset
        let r2 = handle_upload_chunk(
            state.clone(),
            upload_id.clone(),
            data1.len() as u64,
            Body::from(data2.to_vec()),
        )
        .await
        .unwrap();
        assert_eq!(r2.0.received_bytes, full.len() as u64);

        // Complete upload
        let _done = handle_upload_complete(state.clone(), upload_id).await.unwrap();
        let saved = std::fs::read(temp_dir.join("chunked_test.txt")).unwrap();
        assert_eq!(saved, full);

        let _ = std::fs::remove_dir_all(temp_dir);
    }
}
