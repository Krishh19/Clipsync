use axum::body::Body;
use axum::extract::{ConnectInfo, Path as AxumPath, Query, State, WebSocketUpgrade};
use axum::http::{HeaderMap, StatusCode};
use axum::response::IntoResponse;
use axum::routing::{delete, get, post, put};
use axum::{Extension, Json, Router};
use serde::{Deserialize, Serialize};
use std::io::SeekFrom;
use std::net::{IpAddr, SocketAddr};
use std::sync::Arc;
use tokio::io::{AsyncReadExt, AsyncSeekExt};
use tower_http::trace::TraceLayer;
use uuid::Uuid;

use crate::network::{candidate_hosts, get_primary_lan_ip, list_network_endpoints, NetworkEndpoint};
use crate::server::auth::{hash_secret, verify_bearer};
use crate::server::errors::ApiError;
use crate::server::ratelimit::RateLimiter;
use crate::server::upload::{
    handle_file_upload, handle_upload_cancel, handle_upload_chunk, handle_upload_complete,
    handle_upload_init, handle_upload_status, UploadInitRequest, IO_BUFFER_BYTES,
};
use crate::server::ws::handle_ws_upgrade;
use crate::state::AppState;
use crate::storage::ItemRow;

#[derive(Serialize)]
pub struct InfoResponse {
    pub name: String,
    pub device_id: String,
    pub protocol: u32,
    pub hosts: Vec<String>,
    pub endpoints: Vec<NetworkEndpoint>,
    pub max_file_size_mb: u64,
    pub capabilities: Vec<&'static str>,
}

#[derive(Deserialize)]
pub struct PairRequest {
    pub token: String,
    pub device_id: String,
    pub device_name: String,
    pub platform: String,
}

#[derive(Serialize)]
pub struct PairResponse {
    pub device_secret: String,
    pub server_device_id: String,
    pub server_name: String,
}

#[derive(Serialize)]
pub struct PairQrResponse {
    pub url: String,
    pub svg: String,
    pub expires_in_seconds: u64,
}

#[derive(Deserialize)]
pub struct TextRequest {
    pub kind: String,
    pub content: String,
    pub client_id: Option<String>,
}

#[derive(Serialize)]
pub struct TextResponse {
    pub id: String,
}

#[derive(Deserialize)]
pub struct ChunkQuery {
    pub offset: Option<u64>,
}

pub fn create_router(state: Arc<AppState>) -> Router {
    Router::new()
        .route("/api/v1/info", get(get_info))
        .route("/info", get(get_info))
        .route("/api/v1/pair", post(post_pair))
        .route("/pair", post(post_pair))
        .route("/api/v1/pair", delete(delete_pair))
        .route("/pair", delete(delete_pair))
        .route("/api/v1/pair/qr", get(get_pair_qr_endpoint))
        .route("/pair/qr", get(get_pair_qr_endpoint))
        .route("/api/v1/text", post(post_text))
        .route("/text", post(post_text))
        .route("/api/v1/file", post(post_file))
        .route("/file", post(post_file))
        .route("/api/v1/files", post(post_file))
        .route("/files", post(post_file))
        .route("/api/v1/upload/init", post(post_upload_init))
        .route("/api/v1/upload/:id/status", get(get_upload_status))
        .route("/api/v1/upload/:id", put(put_upload_chunk))
        .route("/api/v1/upload/:id/complete", post(post_upload_complete))
        .route("/api/v1/upload/:id", delete(delete_upload))
        .route("/api/v1/files/:id", get(get_file))
        .route("/files/:id", get(get_file))
        .route("/api/v1/events", get(get_events))
        .route("/events", get(get_events))
        .layer(TraceLayer::new_for_http())
        .with_state(state)
}

/// Uses the real socket peer IP injected by `into_make_service_with_connect_info`.
/// Never trusts spoofable X-Forwarded-For headers. Falls back to loopback only in unit tests
/// that serve the router without `ConnectInfo`.
fn extract_client_ip(connect_info: Option<&Extension<ConnectInfo<SocketAddr>>>) -> IpAddr {
    connect_info
        .map(|Extension(ConnectInfo(addr))| addr.ip())
        .unwrap_or_else(|| IpAddr::V4(std::net::Ipv4Addr::new(127, 0, 0, 1)))
}

fn check_auth_and_ip(
    headers: &HeaderMap,
    connect_info: Option<&Extension<ConnectInfo<SocketAddr>>>,
    state: &AppState,
) -> Result<String, ApiError> {
    let ip = extract_client_ip(connect_info);

    if !RateLimiter::is_private_ip(&ip) {
        return Err(ApiError::Unauthorized);
    }

    if state.rate_limiter.is_auth_blocked(ip) {
        return Err(ApiError::RateLimited);
    }

    let auth = headers
        .get(axum::http::header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok());
    match verify_bearer(auth, &state.database) {
        Some(device_id) => {
            state.rate_limiter.record_auth_success(ip);
            state.record_device_seen_throttled(&device_id);
            Ok(device_id)
        }
        None => {
            state.rate_limiter.record_auth_failure(ip);
            Err(ApiError::Unauthorized)
        }
    }
}

async fn get_info(
    connect_info: Option<Extension<ConnectInfo<SocketAddr>>>,
    State(state): State<Arc<AppState>>,
) -> Result<Json<InfoResponse>, ApiError> {
    let ip = extract_client_ip(connect_info.as_ref());
    if !RateLimiter::is_private_ip(&ip) {
        return Err(ApiError::Unauthorized);
    }

    let (name, device_id, max_file_size_mb, custom_host) = {
        let cfg = state.config.read().await;
        (
            cfg.device_name.clone(),
            cfg.server_device_id.clone(),
            cfg.max_file_size_mb,
            cfg.custom_host.clone(),
        )
    };
    let endpoints = list_network_endpoints(custom_host.as_deref());
    let hosts = candidate_hosts(custom_host.as_deref());

    Ok(Json(InfoResponse {
        name,
        device_id,
        protocol: 1,
        hosts,
        endpoints,
        max_file_size_mb,
        capabilities: vec!["chunked_upload_v1", "range_download_v1", "multi_host_v1"],
    }))
}

async fn get_pair_qr_endpoint(
    connect_info: Option<Extension<ConnectInfo<SocketAddr>>>,
    State(state): State<Arc<AppState>>,
) -> Result<Json<PairQrResponse>, ApiError> {
    let ip = extract_client_ip(connect_info.as_ref());
    if !RateLimiter::is_private_ip(&ip) {
        return Err(ApiError::Unauthorized);
    }

    let (port, server_id, server_name, custom_host) = {
        let cfg = state.config.read().await;
        (
            cfg.port,
            cfg.server_device_id.clone(),
            cfg.device_name.clone(),
            cfg.custom_host.clone(),
        )
    };

    let fp = {
        let f = state.cert_fingerprint.read().await;
        if f.is_empty() {
            "0000000000000000000000000000000000000000000000000000000000000000".to_string()
        } else {
            f.clone()
        }
    };

    let all_hosts = candidate_hosts(custom_host.as_deref());
    let primary = all_hosts
        .first()
        .cloned()
        .unwrap_or_else(get_primary_lan_ip);

    let qr_data = state
        .pairing_manager
        .get_qr_data_multi(&primary, &all_hosts, port, &fp, &server_id, &server_name)
        .await
        .ok_or_else(|| ApiError::Internal("Failed to generate QR data".to_string()))?;

    Ok(Json(PairQrResponse {
        url: qr_data.url,
        svg: qr_data.svg,
        expires_in_seconds: qr_data.expires_in_seconds,
    }))
}

async fn post_pair(
    connect_info: Option<Extension<ConnectInfo<SocketAddr>>>,
    State(state): State<Arc<AppState>>,
    Json(req): Json<PairRequest>,
) -> Result<Json<PairResponse>, ApiError> {
    let ip = extract_client_ip(connect_info.as_ref());

    if !RateLimiter::is_private_ip(&ip) {
        return Err(ApiError::Unauthorized);
    }

    if !state.rate_limiter.check_pair_rate(ip) {
        return Err(ApiError::RateLimited);
    }

    let is_valid = state.pairing_manager.consume_token(&req.token).await;
    if !is_valid {
        return Err(ApiError::InvalidToken);
    }

    let secret = state.pairing_manager.generate_device_secret();
    let secret_hash = hash_secret(&secret);

    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);

    let dev_row = crate::storage::DeviceRow {
        id: req.device_id,
        name: req.device_name,
        platform: req.platform,
        secret_hash,
        created_at: now,
        last_seen: now,
        revoked: false,
    };

    state
        .database
        .insert_device(&dev_row)
        .map_err(|e| ApiError::Internal(e.to_string()))?;

    state.emit_devices_changed();

    let cfg = state.config.read().await;
    Ok(Json(PairResponse {
        device_secret: secret,
        server_device_id: cfg.server_device_id.clone(),
        server_name: cfg.device_name.clone(),
    }))
}

async fn delete_pair(
    headers: HeaderMap,
    connect_info: Option<Extension<ConnectInfo<SocketAddr>>>,
    State(state): State<Arc<AppState>>,
) -> Result<StatusCode, ApiError> {
    let device_id = check_auth_and_ip(&headers, connect_info.as_ref(), &state)?;

    state
        .database
        .revoke_device(&device_id)
        .map_err(|e| ApiError::Internal(e.to_string()))?;

    state.emit_devices_changed();

    Ok(StatusCode::NO_CONTENT)
}

async fn post_text(
    headers: HeaderMap,
    connect_info: Option<Extension<ConnectInfo<SocketAddr>>>,
    State(state): State<Arc<AppState>>,
    Json(req): Json<TextRequest>,
) -> Result<(StatusCode, Json<TextResponse>), ApiError> {
    let device_id = check_auth_and_ip(&headers, connect_info.as_ref(), &state)?;

    if req.content.len() > 1024 * 1024 {
        return Err(ApiError::TooLarge("Text exceeds 1 MB limit".to_string()));
    }

    let id = Uuid::new_v4().to_string();

    // Check client_id deduplication (within 60s)
    if let Some(ref client_id) = req.client_id {
        if let Some(existing_id) = state.client_id_dedup.check_or_insert(client_id, &id) {
            return Ok((StatusCode::CREATED, Json(TextResponse { id: existing_id })));
        }
    }

    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0);

    let preview: String = req.content.chars().take(60).collect();
    let kind = req.kind.clone();
    let item = ItemRow {
        id: id.clone(),
        direction: "in".to_string(),
        kind: req.kind,
        device_id: Some(device_id),
        text: Some(req.content.clone()),
        file_path: None,
        file_name: None,
        mime: Some("text/plain".to_string()),
        size: Some(req.content.len() as i64),
        created_at: now,
    };

    state
        .database
        .insert_item(&item)
        .map_err(|e| ApiError::Internal(e.to_string()))?;

    let copy_enabled = {
        let cfg = state.config.read().await;
        cfg.copy_text_links
    };

    if copy_enabled {
        let bg_state = state.clone();
        let text_for_cb = req.content;
        tokio::task::spawn_blocking(move || {
            bg_state.clipboard_writer.write_text(&text_for_cb);
        });
    }

    state.emit_event(
        "clipsync://item-received",
        serde_json::json!({
            "id": id,
            "kind": kind,
            "preview": preview,
        }),
    );
    state.emit_history_changed();

    Ok((StatusCode::CREATED, Json(TextResponse { id })))
}

async fn post_file(
    headers: HeaderMap,
    connect_info: Option<Extension<ConnectInfo<SocketAddr>>>,
    State(state): State<Arc<AppState>>,
    body: Body,
) -> Result<impl IntoResponse, ApiError> {
    let device_id = check_auth_and_ip(&headers, connect_info.as_ref(), &state)?;
    handle_file_upload(headers, state, body, Some(device_id)).await
}

async fn post_upload_init(
    headers: HeaderMap,
    connect_info: Option<Extension<ConnectInfo<SocketAddr>>>,
    State(state): State<Arc<AppState>>,
    Json(req): Json<UploadInitRequest>,
) -> Result<impl IntoResponse, ApiError> {
    let device_id = check_auth_and_ip(&headers, connect_info.as_ref(), &state)?;
    handle_upload_init(state, device_id, req).await
}

async fn get_upload_status(
    headers: HeaderMap,
    connect_info: Option<Extension<ConnectInfo<SocketAddr>>>,
    State(state): State<Arc<AppState>>,
    AxumPath(upload_id): AxumPath<String>,
) -> Result<impl IntoResponse, ApiError> {
    let _device_id = check_auth_and_ip(&headers, connect_info.as_ref(), &state)?;
    handle_upload_status(state, upload_id).await
}

async fn put_upload_chunk(
    headers: HeaderMap,
    connect_info: Option<Extension<ConnectInfo<SocketAddr>>>,
    State(state): State<Arc<AppState>>,
    AxumPath(upload_id): AxumPath<String>,
    Query(query): Query<ChunkQuery>,
    body: Body,
) -> Result<impl IntoResponse, ApiError> {
    let _device_id = check_auth_and_ip(&headers, connect_info.as_ref(), &state)?;
    let offset = query
        .offset
        .or_else(|| {
            headers
                .get("x-upload-offset")
                .and_then(|v| v.to_str().ok())
                .and_then(|s| s.parse::<u64>().ok())
        })
        .ok_or_else(|| ApiError::BadRequest("Missing upload offset".to_string()))?;
    handle_upload_chunk(state, upload_id, offset, body).await
}

async fn post_upload_complete(
    headers: HeaderMap,
    connect_info: Option<Extension<ConnectInfo<SocketAddr>>>,
    State(state): State<Arc<AppState>>,
    AxumPath(upload_id): AxumPath<String>,
) -> Result<impl IntoResponse, ApiError> {
    let _device_id = check_auth_and_ip(&headers, connect_info.as_ref(), &state)?;
    handle_upload_complete(state, upload_id).await
}

async fn delete_upload(
    headers: HeaderMap,
    connect_info: Option<Extension<ConnectInfo<SocketAddr>>>,
    State(state): State<Arc<AppState>>,
    AxumPath(upload_id): AxumPath<String>,
) -> Result<impl IntoResponse, ApiError> {
    let _device_id = check_auth_and_ip(&headers, connect_info.as_ref(), &state)?;
    handle_upload_cancel(state, upload_id).await
}

fn parse_byte_range(header: &str, total: u64) -> Option<(u64, u64)> {
    let spec = header.trim().strip_prefix("bytes=")?;
    let first = spec.split(',').next()?.trim();
    let (start_s, end_s) = first.split_once('-')?;
    if start_s.is_empty() {
        let suffix = end_s.parse::<u64>().ok()?;
        if suffix == 0 || total == 0 {
            return None;
        }
        let start = total.saturating_sub(suffix);
        return Some((start, total - 1));
    }
    let start = start_s.parse::<u64>().ok()?;
    if start >= total {
        return None;
    }
    let end = if end_s.is_empty() {
        total - 1
    } else {
        end_s.parse::<u64>().ok()?.min(total - 1)
    };
    if end < start {
        return None;
    }
    Some((start, end))
}

async fn get_file(
    headers: HeaderMap,
    connect_info: Option<Extension<ConnectInfo<SocketAddr>>>,
    State(state): State<Arc<AppState>>,
    AxumPath(file_id): AxumPath<String>,
) -> Result<impl IntoResponse, ApiError> {
    let _device_id = check_auth_and_ip(&headers, connect_info.as_ref(), &state)?;

    let offer = state
        .get_file_offer(&file_id)
        .await
        .ok_or_else(|| ApiError::NotFound("File offer not found or expired".to_string()))?;

    let mut file = tokio::fs::File::open(&offer.file_path)
        .await
        .map_err(|e| ApiError::Internal(e.to_string()))?;

    let total_size = file
        .metadata()
        .await
        .map(|m| m.len())
        .unwrap_or(offer.size);

    let safe_name: String = offer
        .name
        .chars()
        .filter(|&c| !c.is_control() && c != '"' && c != '\\')
        .collect();

    let mut response_headers = HeaderMap::new();
    response_headers.insert(
        axum::http::header::CONTENT_TYPE,
        offer
            .mime
            .parse()
            .unwrap_or(axum::http::HeaderValue::from_static("application/octet-stream")),
    );
    response_headers.insert(
        axum::http::header::ACCEPT_RANGES,
        axum::http::HeaderValue::from_static("bytes"),
    );
    let disposition = format!("attachment; filename=\"{safe_name}\"");
    if let Ok(val) = disposition.parse() {
        response_headers.insert(axum::http::header::CONTENT_DISPOSITION, val);
    }

    // Support resumable HTTP Range downloads for 400 MB files
    if let Some(range_hdr) = headers
        .get(axum::http::header::RANGE)
        .and_then(|v| v.to_str().ok())
    {
        match parse_byte_range(range_hdr, total_size) {
            Some((start, end)) => {
                let slice_len = end - start + 1;
                file.seek(SeekFrom::Start(start))
                    .await
                    .map_err(|e| ApiError::Internal(e.to_string()))?;
                let limited = file.take(slice_len);
                let stream = tokio_util::io::ReaderStream::with_capacity(limited, IO_BUFFER_BYTES);
                let body = Body::from_stream(stream);
                response_headers.insert(
                    axum::http::header::CONTENT_LENGTH,
                    slice_len
                        .to_string()
                        .parse()
                        .unwrap_or(axum::http::HeaderValue::from_static("0")),
                );
                if let Ok(val) = format!("bytes {start}-{end}/{total_size}").parse() {
                    response_headers.insert(axum::http::header::CONTENT_RANGE, val);
                }
                return Ok((StatusCode::PARTIAL_CONTENT, response_headers, body));
            }
            None => {
                return Err(ApiError::RangeNotSatisfiable(total_size));
            }
        }
    }

    let stream = tokio_util::io::ReaderStream::with_capacity(file, IO_BUFFER_BYTES);
    let body = Body::from_stream(stream);
    response_headers.insert(
        axum::http::header::CONTENT_LENGTH,
        total_size
            .to_string()
            .parse()
            .unwrap_or(axum::http::HeaderValue::from_static("0")),
    );

    Ok((StatusCode::OK, response_headers, body))
}

async fn get_events(
    headers: HeaderMap,
    connect_info: Option<Extension<ConnectInfo<SocketAddr>>>,
    State(state): State<Arc<AppState>>,
    ws: WebSocketUpgrade,
) -> Result<impl IntoResponse, ApiError> {
    let device_id = check_auth_and_ip(&headers, connect_info.as_ref(), &state)?;
    Ok(handle_ws_upgrade(ws, state, device_id).await)
}
