pub mod clipboard;
pub mod commands;
pub mod config;
pub mod discovery;
pub mod hotkey;
pub mod network;
pub mod notify;
pub mod pairing;
pub mod server;
pub mod state;
pub mod storage;
pub mod tray;

use commands::*;
use config::AppConfig;
use state::AppState;
use storage::Database;
use tracing::info;

pub fn run() {
    let log_dir = config::app_data_dir().join("logs");
    let _ = std::fs::create_dir_all(&log_dir);
    let file_appender = tracing_appender::rolling::daily(&log_dir, "clipsync.log");
    let (non_blocking, _guard) = tracing_appender::non_blocking(file_appender);

    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::from_default_env()
                .add_directive(tracing::Level::INFO.into()),
        )
        .with_writer(non_blocking)
        .init();

    info!("Starting ClipSync Desktop Application");

    let cfg = AppConfig::load();
    let db_path = config::app_data_dir().join("clipsync.db");

    if let Some(parent) = db_path.parent() {
        let _ = std::fs::create_dir_all(parent);
    }

    let db = Database::new(&db_path).unwrap_or_else(|e| {
        tracing::error!("Failed to open database at {}: {}, using in-memory", db_path.display(), e);
        Database::new_in_memory().expect("in-memory database fallback failed")
    });

    let app_state = AppState::new(cfg.clone(), db);
    let builder_state = app_state.clone();
    let hotkey_state = app_state.clone();
    let shortcut_plugin = tauri_plugin_global_shortcut::Builder::new()
        .with_handler(move |_app, _shortcut, event| {
            if event.state() == tauri_plugin_global_shortcut::ShortcutState::Pressed {
                let state = hotkey_state.clone();
                tauri::async_runtime::spawn(async move {
                    hotkey::send_clipboard_to_connected_phones(state).await;
                });
            }
        })
        .build();

    use tauri::Manager;

    tauri::Builder::default()
        .plugin(tauri_plugin_single_instance::init(|app, _args, _cwd| {
            if let Some(window) = app.get_webview_window("main") {
                let _ = window.show();
                let _ = window.unminimize();
                let _ = window.set_focus();
            }
        }))
        .plugin(tauri_plugin_opener::init())
        .plugin(shortcut_plugin)
        .manage(builder_state)
        .on_window_event(|window, event| {
            if let tauri::WindowEvent::CloseRequested { api, .. } = event {
                api.prevent_close();
                let _ = window.hide();
                use tauri::Emitter;
                let _ = window.emit("clipsync://window-hidden", ());
            }
        })
        .setup(|app| {
            // Only runs for the primary instance (tauri_plugin_single_instance exits duplicates
            // before setup), preventing duplicate port binds, UDP conflicts, and mDNS records.
            let state = app.state::<std::sync::Arc<AppState>>().inner().clone();
            state.set_app_handle(app.handle().clone());

            let (retention_days, retention_max_items, port) = {
                let cfg = state.config.blocking_read();
                (cfg.retention_days, cfg.retention_max_items, cfg.port)
            };

            if let Err(e) = state.database.clean_retention(retention_days, retention_max_items) {
                tracing::warn!("Failed to run startup retention cleanup: {}", e);
            }
            let _ = state
                .file_manager
                .cleanup_stale_partials(state::DEFAULT_UPLOAD_SESSION_TTL);

            let cleanup_state = state.clone();
            tauri::async_runtime::spawn(async move {
                let mut interval = tokio::time::interval(std::time::Duration::from_secs(600));
                let mut ticks: u64 = 0;
                loop {
                    interval.tick().await;
                    cleanup_state.cleanup_transient_state().await;
                    ticks = ticks.wrapping_add(1);
                    if ticks % 144 == 0 {
                        let (days, max_items) = {
                            let cfg = cleanup_state.config.read().await;
                            (cfg.retention_days, cfg.retention_max_items)
                        };
                        if let Err(e) = cleanup_state.database.clean_retention(days, max_items) {
                            tracing::warn!("Failed to run periodic retention cleanup: {}", e);
                        } else {
                            tracing::info!("Periodic retention cleanup completed");
                        }
                    }
                }
            });

            let watcher_state = state.clone();
            state.clipboard_watcher.start_gated(
                state.last_written_clipboard.clone(),
                state.auto_send_enabled.clone(),
                state.is_paused.clone(),
                move |text| {
                    let s = watcher_state.clone();
                    tauri::async_runtime::spawn(async move {
                        let has_clients = {
                            let clients = s.ws_clients.read().await;
                            !clients.is_empty()
                        };
                        if !has_clients {
                            return;
                        }
                        let now = std::time::SystemTime::now()
                            .duration_since(std::time::UNIX_EPOCH)
                            .unwrap_or_default()
                            .as_secs() as i64;
                        let id = uuid::Uuid::new_v4().to_string();
                        let size = text.len() as i64;
                        let msg = server::ws::WsServerMessage::Text {
                            id: id.clone(),
                            kind: "text".to_string(),
                            content: text.clone(),
                            ts: now,
                        };
                        s.broadcast_ws_message(msg).await;

                        let item = storage::ItemRow {
                            id,
                            direction: "out".to_string(),
                            kind: "text".to_string(),
                            device_id: None,
                            text: Some(text),
                            file_path: None,
                            file_name: None,
                            mime: Some("text/plain".to_string()),
                            size: Some(size),
                            created_at: now,
                        };
                        let _ = s.database.insert_item(&item);
                        s.emit_history_changed();
                    });
                },
            );

            let udp_state = state.clone();
            tauri::async_runtime::spawn(async move {
                network::run_udp_discovery_responder(udp_state).await;
            });

            let server_state = state.clone();
            tauri::async_runtime::spawn(async move {
                match server::start_server(server_state.clone(), port, true).await {
                    Ok(handle) => {
                        let (device_id, device_name, fp) = {
                            let cfg = server_state.config.read().await;
                            let fp = server_state.cert_fingerprint.read().await;
                            (cfg.server_device_id.clone(), cfg.device_name.clone(), fp.clone())
                        };

                        if let Some(ref discovery) = *server_state.discovery {
                            if let Err(e) = discovery.register_service(&device_id, &device_name, handle.port, &fp) {
                                tracing::warn!("Failed to register mDNS service: {}", e);
                            }
                        }
                        *server_state.server_handle.lock().unwrap() = Some(handle);
                    }
                    Err(e) => {
                        tracing::error!("Failed to start server: {}", e);
                    }
                }
            });

            if let Err(e) = tray::setup_tray(app.handle()) {
                tracing::warn!("Failed to setup system tray: {}", e);
            }

            let send_hotkey = {
                let state = app.state::<std::sync::Arc<AppState>>();
                let cfg = state.config.blocking_read();
                cfg.send_hotkey.clone()
            };
            use tauri_plugin_global_shortcut::{GlobalShortcutExt, Shortcut};
            if let Ok(shortcut) = send_hotkey.parse::<Shortcut>() {
                if let Err(e) = app.global_shortcut().register(shortcut) {
                    tracing::warn!("Failed to register global hotkey {}: {}", send_hotkey, e);
                } else {
                    tracing::info!("Registered global hotkey: {}", send_hotkey);
                }
            }

            let args: Vec<String> = std::env::args().collect();
            if args.iter().any(|arg| arg == "--minimized") {
                if let Some(window) = app.get_webview_window("main") {
                    let _ = window.hide();
                }
            }
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            get_status,
            get_network_endpoints,
            get_pair_qr,
            list_devices,
            revoke_device,
            get_history,
            get_item_text,
            delete_history_item,
            clear_history,
            get_settings,
            set_settings,
            open_folder,
            open_file,
            reveal_in_folder,
            get_thumbnail_base64,
            read_image_base64,
            pick_file,
            get_file_info,
            send_text_to_phone,
            send_file_to_phone,
            copy_history_item,
            toggle_pause_receiving,
            get_pause_status,
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}
