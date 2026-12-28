use serde::Serialize;
use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tauri::Emitter;
use tokio::sync::{mpsc, RwLock};

use crate::clipboard::{ClipboardWatcher, ClipboardWriter};
use crate::config::AppConfig;
use crate::pairing::PairingManager;
use crate::server::dedup::ClientIdDedup;
use crate::server::ratelimit::RateLimiter;
use crate::server::ws::WsServerMessage;
use crate::storage::{Database, FileManager};

pub const DEFAULT_FILE_OFFER_TTL: Duration = Duration::from_secs(2 * 3600);
pub const DEFAULT_UPLOAD_SESSION_TTL: Duration = Duration::from_secs(24 * 3600);

#[derive(Clone)]
pub struct FileOffer {
    pub id: String,
    pub name: String,
    pub file_path: PathBuf,
    pub mime: String,
    pub size: u64,
    pub created_at: Instant,
}

#[derive(Clone)]
pub struct UploadSession {
    pub id: String,
    pub file_name: String,
    pub partial_path: PathBuf,
    pub mime: String,
    pub total_size: u64,
    pub received_bytes: u64,
    pub client_id: Option<String>,
    pub device_id: Option<String>,
    pub expected_sha256: Option<String>,
    pub created_at: Instant,
    pub updated_at: Instant,
}

#[derive(Clone, Serialize)]
pub struct TransferProgressEvent {
    pub id: String,
    pub file_name: String,
    pub direction: &'static str,
    pub bytes: u64,
    pub total_bytes: u64,
    pub done: bool,
}

pub struct AppState {
    pub config: Arc<RwLock<AppConfig>>,
    pub database: Database,
    pub file_manager: FileManager,
    pub pairing_manager: PairingManager,
    pub clipboard_writer: ClipboardWriter,
    pub clipboard_watcher: ClipboardWatcher,
    pub ws_clients: Arc<RwLock<HashMap<String, mpsc::Sender<WsServerMessage>>>>,
    pub file_offers: Arc<RwLock<HashMap<String, FileOffer>>>,
    pub upload_sessions: Arc<RwLock<HashMap<String, UploadSession>>>,
    pub last_written_clipboard: Arc<Mutex<Option<Vec<u8>>>>,
    pub last_seen_cache: Arc<Mutex<HashMap<String, Instant>>>,
    pub client_id_dedup: Arc<ClientIdDedup>,
    pub rate_limiter: Arc<RateLimiter>,
    pub cert_fingerprint: Arc<RwLock<String>>,
    pub discovery: Arc<Option<crate::discovery::MdnsDiscovery>>,
    pub is_paused: Arc<AtomicBool>,
    pub auto_send_enabled: Arc<AtomicBool>,
    pub server_handle: Arc<Mutex<Option<crate::server::ServerHandle>>>,
    pub app_handle: Arc<Mutex<Option<tauri::AppHandle>>>,
}

impl AppState {
    pub fn new(cfg: AppConfig, db: Database) -> Arc<Self> {
        let save_folder = PathBuf::from(&cfg.save_folder);
        let last_written = Arc::new(Mutex::new(None));
        let clipboard_writer = ClipboardWriter::new(last_written.clone());
        let clipboard_watcher = ClipboardWatcher::new();
        let discovery = Arc::new(crate::discovery::MdnsDiscovery::new().ok());
        let is_paused = Arc::new(AtomicBool::new(false));
        let auto_send_enabled = Arc::new(AtomicBool::new(cfg.auto_send_clipboard));

        Arc::new(Self {
            config: Arc::new(RwLock::new(cfg)),
            database: db,
            file_manager: FileManager::new(save_folder),
            pairing_manager: PairingManager::new(),
            clipboard_writer,
            clipboard_watcher,
            ws_clients: Arc::new(RwLock::new(HashMap::new())),
            file_offers: Arc::new(RwLock::new(HashMap::new())),
            upload_sessions: Arc::new(RwLock::new(HashMap::new())),
            last_written_clipboard: last_written,
            last_seen_cache: Arc::new(Mutex::new(HashMap::new())),
            client_id_dedup: Arc::new(ClientIdDedup::default()),
            rate_limiter: Arc::new(RateLimiter::default()),
            cert_fingerprint: Arc::new(RwLock::new(String::new())),
            discovery,
            is_paused,
            auto_send_enabled,
            server_handle: Arc::new(Mutex::new(None)),
            app_handle: Arc::new(Mutex::new(None)),
        })
    }

    pub fn set_app_handle(&self, handle: tauri::AppHandle) {
        let mut guard = self.app_handle.lock().unwrap();
        *guard = Some(handle);
    }

    pub fn emit_event<S: Serialize + Clone>(&self, event_name: &str, payload: S) {
        let handle_opt = self.app_handle.lock().unwrap().clone();
        if let Some(handle) = handle_opt {
            let _ = handle.emit(event_name, payload);
        }
    }

    pub fn emit_state_changed(&self) {
        self.emit_event("clipsync://state-changed", ());
    }

    pub fn emit_history_changed(&self) {
        self.emit_event("clipsync://history-changed", ());
    }

    pub fn emit_devices_changed(&self) {
        self.emit_event("clipsync://devices-changed", ());
    }

    pub fn set_auto_send(&self, enabled: bool) {
        self.auto_send_enabled.store(enabled, Ordering::Relaxed);
    }

    pub fn record_device_seen_throttled(&self, device_id: &str) {
        let should_update = {
            let mut cache = self.last_seen_cache.lock().unwrap();
            let now = Instant::now();
            match cache.get(device_id) {
                Some(prev) if now.duration_since(*prev) < Duration::from_secs(30) => false,
                _ => {
                    if cache.len() > 256 {
                        cache.retain(|_, t| now.duration_since(*t) < Duration::from_secs(300));
                    }
                    cache.insert(device_id.to_string(), now);
                    true
                }
            }
        };
        if should_update {
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs() as i64)
                .unwrap_or(0);
            let _ = self.database.update_last_seen(device_id, now);
        }
    }

    pub async fn register_ws_client(&self, device_id: &str, sender: mpsc::Sender<WsServerMessage>) {
        {
            let mut clients = self.ws_clients.write().await;
            clients.insert(device_id.to_string(), sender);
        }
        self.record_device_seen_throttled(device_id);
        self.emit_state_changed();
    }

    pub async fn unregister_ws_client(&self, device_id: &str) {
        {
            let mut clients = self.ws_clients.write().await;
            clients.remove(device_id);
        }
        self.emit_state_changed();
    }

    pub async fn broadcast_ws_message(&self, message: WsServerMessage) {
        let clients = self.ws_clients.read().await;
        for (device_id, tx) in clients.iter() {
            if let Err(e) = tx.send(message.clone()).await {
                tracing::warn!("Failed to deliver WS message to device {}: {}", device_id, e);
            }
        }
    }

    pub async fn add_file_offer(&self, offer: FileOffer) {
        let mut offers = self.file_offers.write().await;
        // Evict expired offers opportunistically when growing
        if offers.len() >= 32 {
            offers.retain(|_, o| o.created_at.elapsed() < DEFAULT_FILE_OFFER_TTL);
        }
        offers.insert(offer.id.clone(), offer);
    }

    pub async fn get_file_offer(&self, id: &str) -> Option<FileOffer> {
        let offers = self.file_offers.read().await;
        offers.get(id).and_then(|o| {
            if o.created_at.elapsed() < DEFAULT_FILE_OFFER_TTL {
                Some(o.clone())
            } else {
                None
            }
        })
    }

    pub async fn cleanup_transient_state(&self) {
        {
            let mut offers = self.file_offers.write().await;
            offers.retain(|_, o| o.created_at.elapsed() < DEFAULT_FILE_OFFER_TTL);
        }
        let stale_paths: Vec<PathBuf> = {
            let mut sessions = self.upload_sessions.write().await;
            let mut expired = Vec::new();
            sessions.retain(|_, s| {
                if s.updated_at.elapsed() >= DEFAULT_UPLOAD_SESSION_TTL {
                    expired.push(s.partial_path.clone());
                    false
                } else {
                    true
                }
            });
            expired
        };
        for p in stale_paths {
            let _ = tokio::fs::remove_file(p).await;
        }
        self.rate_limiter.prune_stale();
        let _ = self.file_manager.cleanup_stale_partials(DEFAULT_UPLOAD_SESSION_TTL);
    }
}
