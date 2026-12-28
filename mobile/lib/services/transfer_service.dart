import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value, InsertMode;
import 'package:uuid/uuid.dart';

import '../core/api_client.dart';
import '../core/models.dart';
import '../core/resolver.dart';
import '../data/db.dart';
import '../data/secure_store.dart';

class TransferService {
  static const int maxTextSizeBytes = 1024 * 1024; // 1 MB limit
  static const int maxFileSizeBytes = 400 * 1024 * 1024; // 400 MB limit
  static const int _maxInMemoryQueueItems = 30;

  final SecureStore secureStore;
  final ApiClient? customClient;
  final AppDatabase? database;
  final List<TransferItem> _queue = [];
  final Map<String, Completer<TransferItem>> _completers = {};
  final Map<String, CancelToken> _cancelTokens = {};
  final Map<String, int> _lastProgressEmitMs = {};
  final Map<String, double> _lastProgressValue = {};
  bool _isProcessing = false;

  final StreamController<List<TransferItem>> _queueController =
      StreamController<List<TransferItem>>.broadcast();

  Stream<List<TransferItem>> get queueStream => _queueController.stream;
  List<TransferItem> get queue => List.unmodifiable(_queue);

  TransferService({required this.secureStore, this.customClient, this.database});

  /// Enqueues text to send to PC.
  /// Validates <= 1 MB limit before enqueueing and checks LoopPrevention.
  Future<TransferItem> sendText(String content, {String kind = 'text'}) async {
    if (LoopPrevention.isIncoming(content)) {
      throw const LoopDetectedException();
    }
    final bytes = utf8.encode(content);
    if (bytes.length > maxTextSizeBytes) {
      throw ArgumentError(
        'Text size (${bytes.length} bytes) exceeds maximum limit of 1 MB',
      );
    }

    final item = TransferItem(
      id: const Uuid().v4(),
      direction: 'out',
      kind: kind,
      label: content.length > 50 ? '${content.substring(0, 50)}...' : content,
      content: content,
      size: bytes.length,
      status: 'queued',
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    _enqueue(item);
    return item;
  }

  /// Enqueues text and waits until it finishes sending or fails.
  Future<TransferItem> sendTextAndWait(String content, {String kind = 'text'}) async {
    final item = await sendText(content, kind: kind);
    return waitForItem(item.id);
  }

  /// Enqueues file (up to 400 MB) to stream to PC using resumable chunked upload.
  Future<TransferItem> sendFile(File file, {String? fileName}) async {
    final length = await file.length();
    if (length > maxFileSizeBytes) {
      throw ArgumentError(
        'File size ($length bytes) exceeds maximum limit of 400 MB',
      );
    }

    final name = fileName ?? file.uri.pathSegments.last;
    final item = TransferItem(
      id: const Uuid().v4(),
      direction: 'out',
      kind: _inferKind(name),
      label: name,
      filePath: file.path,
      size: length,
      status: 'queued',
      createdAt: DateTime.now().millisecondsSinceEpoch,
    );
    _enqueue(item);
    return item;
  }

  /// Enqueues file and awaits real completion (used by ShareReceiverScreen so it never closes early!).
  Future<TransferItem> sendFileAndWait(File file, {String? fileName}) async {
    final item = await sendFile(file, fileName: fileName);
    return waitForItem(item.id);
  }

  Future<TransferItem> waitForItem(String id) {
    final existing = _queue.where((e) => e.id == id).firstOrNull;
    if (existing != null &&
        (existing.status == 'done' || existing.status == 'failed')) {
      if (existing.status == 'failed') {
        return Future.error(Exception(existing.error ?? 'Transfer failed'));
      }
      return Future.value(existing);
    }
    return (_completers[id] ??= Completer<TransferItem>()).future;
  }

  void cancelTransfer(String id) {
    _cancelTokens[id]?.cancel('Cancelled by user');
    _updateStatus(id, 'failed', error: 'Cancelled');
  }

  void _enqueue(TransferItem item) {
    _queue.insert(0, item);
    _trimFinishedQueueItems();
    _emitQueue();
    _processNext();
  }

  void _trimFinishedQueueItems() {
    if (_queue.length <= _maxInMemoryQueueItems) return;
    int removed = 0;
    for (int i = _queue.length - 1;
        i >= 0 && _queue.length - removed > _maxInMemoryQueueItems;
        i--) {
      final s = _queue[i].status;
      if (s == 'done' || s == 'failed') {
        final id = _queue[i].id;
        _lastProgressEmitMs.remove(id);
        _lastProgressValue.remove(id);
        _queue.removeAt(i);
        removed++;
      }
    }
  }

  void _emitQueue() {
    if (!_queueController.isClosed) {
      _queueController.add(List.unmodifiable(_queue));
    }
  }

  void _processNext() async {
    if (_isProcessing) return;
    final nextIndex = _queue.indexWhere((e) => e.status == 'queued');
    if (nextIndex == -1) return;

    _isProcessing = true;
    final item = _queue[nextIndex];
    final cancelToken = CancelToken();
    _cancelTokens[item.id] = cancelToken;
    _updateStatus(item.id, 'sending', progress: 0.0);

    try {
      var client = customClient ?? await _buildClient();

      await executeWithRetry(() async {
        try {
          if (item.kind == 'text' || item.kind == 'link') {
            await client.sendText(
              content: item.content ?? item.label,
              kind: item.kind,
              clientId: item.id,
            );
          } else if (item.filePath != null) {
            final file = File(item.filePath!);
            await client.sendFile(
              file: file,
              fileName: item.label,
              clientId: item.id,
              cancelToken: cancelToken,
              onProgress: (sent, total) {
                if (total > 0) {
                  final prog = (sent / total).clamp(0.0, 1.0);
                  _updateProgressThrottled(item.id, prog);
                }
              },
            );
          }
        } on DioException catch (e) {
          // If network/host changed (Wi-Fi/VPN switch), re-resolve PC before retrying!
          final status = e.response?.statusCode;
          if (customClient == null &&
              e.type != DioExceptionType.cancel &&
              (status == null || status >= 500)) {
            final resolved = await _tryReResolve();
            if (resolved != null) {
              client = await _buildClient();
            }
          }
          rethrow;
        }
      });

      _updateStatus(item.id, 'done', progress: 1.0);
      final doneItem = _queue.where((e) => e.id == item.id).firstOrNull ??
          item.copyWith(status: 'done', progress: 1.0);
      _completers.remove(item.id)?.complete(doneItem);

      if (database != null) {
        try {
          await database!.into(database!.transfers).insert(
                TransfersCompanion.insert(
                  id: item.id,
                  direction: 'out',
                  kind: item.kind,
                  label: item.label,
                  filePath: Value(item.filePath),
                  size: item.size,
                  status: 'done',
                  createdAt: item.createdAt,
                ),
                mode: InsertMode.insertOrReplace,
              );
        } catch (_) {}
      }
    } catch (e) {
      final errMsg = e.toString().replaceFirst('Exception: ', '');
      _updateStatus(item.id, 'failed', error: errMsg);
      _completers.remove(item.id)?.completeError(e);
    } finally {
      _cancelTokens.remove(item.id);
      _lastProgressEmitMs.remove(item.id);
      _lastProgressValue.remove(item.id);
      _trimFinishedQueueItems();
      _isProcessing = false;
      _processNext();
    }
  }

  Future<ResolvedHost?> _tryReResolve() async {
    final targetId = await secureStore.getPcDeviceId();
    final fp = await secureStore.getPcFingerprint();
    final isDev = await secureStore.isDevMode();
    if (isDev || targetId == null || fp == null || fp.isEmpty || fp == 'dev') {
      return null;
    }
    return PcResolver.resolvePc(
      targetDeviceId: targetId,
      fingerprint: fp,
      secureStore: secureStore,
      stage1Timeout: const Duration(milliseconds: 1200),
      stage2Timeout: const Duration(seconds: 3),
    );
  }

  Future<ApiClient> _buildClient() async {
    final host = await secureStore.getPcHost();
    final port = await secureStore.getPcPort();
    final fp = await secureStore.getPcFingerprint();
    final secret = await secureStore.getPcSecret();
    final isDev = await secureStore.isDevMode();

    if (host == null || port == null || secret == null) {
      throw Exception('PC not configured');
    }

    return ApiClient.fromConfig(
      host: host,
      port: port,
      fingerprint: fp,
      deviceSecret: secret,
      isDevPlainHttp: isDev,
    );
  }

  /// Retries twice with exponential backoff on network errors only.
  /// Never retries on 4xx HTTP responses or user cancellations.
  static Future<T> executeWithRetry<T>(
    Future<T> Function() action, {
    int maxAttempts = 3,
    Duration baseDelay = const Duration(milliseconds: 500),
  }) async {
    int attempts = 0;
    while (true) {
      try {
        attempts++;
        return await action();
      } catch (e) {
        if (e is DioException) {
          if (e.type == DioExceptionType.cancel) rethrow;
          final statusCode = e.response?.statusCode;
          if (statusCode != null && statusCode >= 400 && statusCode < 500) {
            rethrow;
          }
        }
        if (attempts >= maxAttempts) {
          rethrow;
        }
        await Future.delayed(baseDelay * attempts);
      }
    }
  }

  void _updateStatus(
    String id,
    String status, {
    double? progress,
    String? error,
  }) {
    final idx = _queue.indexWhere((e) => e.id == id);
    if (idx != -1) {
      _queue[idx] = _queue[idx].copyWith(
        status: status,
        progress: progress,
        error: error,
      );
      _emitQueue();
    }
  }

  /// Emits progress at most every 100 ms or when progress advances >= 1%,
  /// eliminating thousands of UI rebuilds during 400 MB transfers.
  void _updateProgressThrottled(String id, double progress) {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final lastMs = _lastProgressEmitMs[id] ?? 0;
    final lastVal = _lastProgressValue[id] ?? -1.0;

    if (progress < 1.0 &&
        (nowMs - lastMs) < 100 &&
        (progress - lastVal) < 0.01) {
      return;
    }

    _lastProgressEmitMs[id] = nowMs;
    _lastProgressValue[id] = progress;

    final idx = _queue.indexWhere((e) => e.id == id);
    if (idx != -1) {
      _queue[idx] = _queue[idx].copyWith(progress: progress);
      _emitQueue();
    }
  }

  static String _inferKind(String fileName) {
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.png') ||
        lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.webp')) {
      return 'image';
    }
    if (lower.endsWith('.mp4') ||
        lower.endsWith('.mov') ||
        lower.endsWith('.mkv') ||
        lower.endsWith('.webm')) {
      return 'video';
    }
    return 'file';
  }

  void dispose() {
    for (final token in _cancelTokens.values) {
      token.cancel('Disposed');
    }
    _cancelTokens.clear();
    _queueController.close();
  }
}
