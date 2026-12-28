import 'dart:async';
import 'dart:io';
import 'package:drift/drift.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';

import '../core/api_client.dart';
import '../core/events_client.dart';
import '../core/models.dart';
import '../core/resolver.dart';
import '../data/db.dart';
import '../data/secure_store.dart';
import 'notifications.dart';

typedef ClipboardSetter = Future<void> Function(String text);
typedef FileDownloader = Future<String?> Function(String fileId, String fileName);
typedef EventsClientFactory = EventsClient Function({
  required String host,
  required int port,
  required String fingerprint,
  required String secret,
  void Function(WsEvent event)? onEvent,
  void Function(Object error)? onError,
});

class DownloadProgress {
  final String fileId;
  final String fileName;
  final int received;
  final int total;

  const DownloadProgress({
    required this.fileId,
    required this.fileName,
    required this.received,
    required this.total,
  });

  double get fraction => total > 0 ? (received / total).clamp(0.0, 1.0) : 0.0;
}

class EventsService {
  final SecureStore secureStore;
  final AppDatabase? database;
  final ApiClient? apiClient;
  final ClipboardSetter? clipboardSetter;
  final FileDownloader? fileDownloader;
  final EventsClientFactory? clientFactory;

  EventsClient? _client;
  bool _isRunning = false;
  bool _isWsConnected = false;
  final Set<String> _activeDownloads = {};
  final Map<String, DownloadProgress> _downloadProgressMap = {};
  final Map<String, int> _lastDownloadEmitMs = {};

  final StreamController<bool> _connectionController = StreamController<bool>.broadcast();
  final StreamController<List<DownloadProgress>> _downloadsController =
      StreamController<List<DownloadProgress>>.broadcast();

  EventsService({
    required this.secureStore,
    this.database,
    this.apiClient,
    this.clipboardSetter,
    this.fileDownloader,
    this.clientFactory,
  });

  bool get isRunning => _isRunning;
  bool get isWsConnected => _isWsConnected;
  Stream<bool> get connectionStream => _connectionController.stream;
  Stream<List<DownloadProgress>> get downloadsStream => _downloadsController.stream;
  List<DownloadProgress> get activeDownloads =>
      List.unmodifiable(_downloadProgressMap.values);
  EventsClient? get client => _client;

  Future<void> start() async {
    if (_isRunning) return;
    _isRunning = true;

    final host = await secureStore.getPcHost();
    final port = await secureStore.getPcPort();
    final fp = await secureStore.getPcFingerprint();
    final secret = await secureStore.getPcSecret();
    final targetId = await secureStore.getPcDeviceId();

    if (host == null || port == null || fp == null || secret == null) {
      _isRunning = false;
      return;
    }

    if (clientFactory != null) {
      _client = clientFactory!(
        host: host,
        port: port,
        fingerprint: fp,
        secret: secret,
        onEvent: handleEvent,
        onError: (err) {},
      );
    } else {
      _client = EventsClient(
        host: host,
        port: port,
        fingerprint: fp,
        secret: secret,
        onEvent: handleEvent,
        onError: (err) {},
        onConnectionChanged: (connected) {
          _isWsConnected = connected;
          if (!_connectionController.isClosed) {
            _connectionController.add(connected);
          }
        },
        onResolveNeeded: (targetId == null || targetId.isEmpty)
            ? null
            : () async {
                final hit = await PcResolver.resolvePc(
                  targetDeviceId: targetId,
                  fingerprint: fp,
                  secureStore: secureStore,
                  stage1Timeout: const Duration(milliseconds: 1500),
                  stage2Timeout: const Duration(seconds: 4),
                );
                if (hit == null) return null;
                return (host: hit.host, port: hit.port);
              },
      );
    }
    _client?.connect();
  }

  /// Processes incoming WsEvent. Always auto-downloads offered files up to 400 MB via
  /// resumable streaming directly to disk (.part -> rename) with minimal RAM.
  Future<void> handleEvent(WsEvent event) async {
    final senderName = await secureStore.getPcName() ?? 'PC';

    if (event.type == 'text') {
      final content = event.data['content'] as String? ?? '';
      final id = (event.data['id']?.toString() ?? const Uuid().v4()).hashCode & 0x7fffffff;

      LoopPrevention.markIncoming(content);

      await insertHistoryItem(
        direction: 'in',
        kind: (content.startsWith('http://') || content.startsWith('https://'))
            ? 'link'
            : 'text',
        label: content,
        size: content.length,
        status: 'done',
      );

      await NotificationsService.showTextReceived(
        id: id,
        senderName: senderName,
        text: content,
      );
    } else if (event.type == 'file_offer') {
      final fileId = event.data['id']?.toString() ?? '';
      final fileName = event.data['name'] as String? ?? 'File';
      final size = (event.data['size'] as num?)?.toInt();
      final id = fileId.hashCode & 0x7fffffff;

      await NotificationsService.showFileOffer(
        id: id,
        senderName: senderName,
        fileName: fileName,
        fileId: fileId,
        size: size,
      );

      if (fileId.isNotEmpty) {
        unawaited(handleDownloadAction(fileId: fileId, fileName: fileName, size: size));
      }
    }
  }

  Future<void> handleNotificationAction({
    required String actionId,
    required String payload,
  }) async {
    if (actionId == 'copy_action') {
      await handleCopyAction(payload);
    } else if (actionId == 'download_action') {
      final parts = payload.split('|');
      final fileId = parts.first;
      final fileName = parts.length > 1 ? parts.sublist(1).join('|') : 'downloaded_file';
      await handleDownloadAction(fileId: fileId, fileName: fileName);
    }
  }

  Future<void> handleCopyAction(String content) async {
    LoopPrevention.markIncoming(content);

    if (clipboardSetter != null) {
      await clipboardSetter!(content);
    } else {
      await Clipboard.setData(ClipboardData(text: content));
    }

    await insertHistoryItem(
      direction: 'in',
      kind: (content.startsWith('http://') || content.startsWith('https://'))
          ? 'link'
          : 'text',
      label: content.length > 50 ? '${content.substring(0, 50)}...' : content,
      size: content.length,
      status: 'done',
    );
  }

  /// Downloads file from PC via resumable Range GET /api/v1/files/:id and records in history.
  /// Deduplicates concurrent requests for the same fileId so a 400 MB file is never downloaded twice.
  Future<String?> handleDownloadAction({
    required String fileId,
    required String fileName,
    int? size,
  }) async {
    if (_activeDownloads.contains(fileId)) return null;
    _activeDownloads.add(fileId);

    String? savedPath;
    try {
      if (fileDownloader != null) {
        savedPath = await fileDownloader!(fileId, fileName);
      } else {
        savedPath = await _downloadFileDirect(
          fileId: fileId,
          fileName: fileName,
          expectedSize: size,
        );
      }
    } finally {
      _activeDownloads.remove(fileId);
      _downloadProgressMap.remove(fileId);
      _lastDownloadEmitMs.remove(fileId);
      if (!_downloadsController.isClosed) {
        _downloadsController.add(activeDownloads);
      }
    }

    await insertHistoryItem(
      direction: 'in',
      kind: ApiClient.inferMimeType(fileName).startsWith('image/')
          ? 'image'
          : (ApiClient.inferMimeType(fileName).startsWith('video/')
              ? 'video'
              : 'file'),
      label: fileName,
      size: size ?? 0,
      status: savedPath != null ? 'done' : 'failed',
      filePath: savedPath,
    );

    return savedPath;
  }

  Future<String?> _downloadFileDirect({
    required String fileId,
    required String fileName,
    int? expectedSize,
  }) async {
    try {
      final host = await secureStore.getPcHost();
      final port = await secureStore.getPcPort();
      final fp = await secureStore.getPcFingerprint();
      final secret = await secureStore.getPcSecret();

      if (host == null || port == null || fp == null || secret == null) {
        return null;
      }

      final client = apiClient ??
          ApiClient.fromConfig(
            host: host,
            port: port,
            fingerprint: fp,
            deviceSecret: secret,
          );

      final saveDir = await getDownloadsFolder();
      final destinationPath = await _getUniqueFilePath(saveDir, fileName);

      _downloadProgressMap[fileId] = DownloadProgress(
        fileId: fileId,
        fileName: fileName,
        received: 0,
        total: expectedSize ?? -1,
      );
      if (!_downloadsController.isClosed) {
        _downloadsController.add(activeDownloads);
      }

      await client.downloadFile(
        fileId: fileId,
        destinationPath: destinationPath,
        onProgress: (received, total) {
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          final lastMs = _lastDownloadEmitMs[fileId] ?? 0;
          if (nowMs - lastMs < 150 && (total <= 0 || received < total)) return;
          _lastDownloadEmitMs[fileId] = nowMs;

          _downloadProgressMap[fileId] = DownloadProgress(
            fileId: fileId,
            fileName: fileName,
            received: received,
            total: total > 0 ? total : (expectedSize ?? -1),
          );
          if (!_downloadsController.isClosed) {
            _downloadsController.add(activeDownloads);
          }
        },
      );

      return destinationPath;
    } catch (_) {
      return null;
    }
  }

  static Future<String> _getUniqueFilePath(Directory dir, String fileName) async {
    final safeName = p.basename(fileName).replaceAll(RegExp(r'[<>:"/\\|?*]'), '_');
    var candidate = p.join(dir.path, safeName);
    if (!await File(candidate).exists()) return candidate;
    final stem = p.basenameWithoutExtension(safeName);
    final ext = p.extension(safeName);
    int idx = 1;
    while (true) {
      candidate = p.join(dir.path, '$stem ($idx)$ext');
      if (!await File(candidate).exists()) return candidate;
      idx++;
    }
  }

  static Future<Directory> getDownloadsFolder() async {
    try {
      final dirs = await getExternalStorageDirectories(
        type: StorageDirectory.downloads,
      );
      if (dirs != null && dirs.isNotEmpty) {
        return dirs.first;
      }
    } catch (_) {}
    try {
      final dir = await getDownloadsDirectory();
      if (dir != null) return dir;
    } catch (_) {}
    return await getApplicationDocumentsDirectory();
  }

  Future<void> insertHistoryItem({
    required String direction,
    required String kind,
    required String label,
    required int size,
    required String status,
    String? filePath,
  }) async {
    if (database == null) return;
    try {
      await database!.into(database!.transfers).insert(
            TransfersCompanion.insert(
              id: const Uuid().v4(),
              direction: direction,
              kind: kind,
              label: label,
              filePath: Value(filePath),
              size: size,
              status: status,
              createdAt: DateTime.now().millisecondsSinceEpoch,
            ),
            mode: InsertMode.insertOrReplace,
          );
    } catch (_) {}
  }

  void stop() {
    _isRunning = false;
    _isWsConnected = false;
    if (!_connectionController.isClosed) {
      _connectionController.add(false);
    }
    _client?.dispose();
    _client = null;
  }
}
