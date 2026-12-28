import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:uuid/uuid.dart';

import 'models.dart';
import 'pinned_client.dart';

class ChunkedUploadSession {
  final String uploadId;
  final int chunkSize;
  final int receivedBytes;
  final int totalSize;

  const ChunkedUploadSession({
    required this.uploadId,
    required this.chunkSize,
    required this.receivedBytes,
    required this.totalSize,
  });
}

class ApiClient {
  static const int maxTextSizeBytes = 1024 * 1024; // 1 MB limit
  static const int maxFileSizeBytes = 400 * 1024 * 1024; // 400 MB limit
  static const int chunkThresholdBytes = 4 * 1024 * 1024; // Use resumable chunks > 4 MB
  static const int defaultChunkSizeBytes = 4 * 1024 * 1024; // 4 MB chunks

  final Dio dio;

  ApiClient({required this.dio});

  factory ApiClient.fromConfig({
    required String host,
    required int port,
    String? fingerprint,
    String? deviceSecret,
    bool isDevPlainHttp = false,
  }) {
    final scheme = isDevPlainHttp ? 'http' : 'https';
    final formattedHost = host.contains(':') && !host.startsWith('[') ? '[$host]' : host;
    final baseUrl = '$scheme://$formattedHost:$port/api/v1';
    final Dio dio;
    if (isDevPlainHttp || fingerprint == null || fingerprint.isEmpty || fingerprint == 'dev') {
      dio = Dio(
        BaseOptions(
          baseUrl: baseUrl,
          connectTimeout: const Duration(seconds: 6),
          sendTimeout: const Duration(minutes: 2),
          receiveTimeout: const Duration(minutes: 2),
          headers: {
            if (deviceSecret != null && deviceSecret.isNotEmpty)
              'Authorization': 'Bearer $deviceSecret',
          },
        ),
      );
    } else {
      dio = PinnedClient.createDio(
        baseUrl: baseUrl,
        expectedFingerprint: fingerprint,
        bearerToken: deviceSecret,
      );
    }
    return ApiClient(dio: dio);
  }

  /// GET /api/v1/info
  Future<ServerInfo> getInfo() async {
    final response = await dio.get<Map<String, dynamic>>('/info');
    return ServerInfo.fromJson(response.data ?? {});
  }

  /// POST /api/v1/pair
  Future<PairResponse> pair({
    required String token,
    required String deviceId,
    required String deviceName,
    String platform = 'android',
  }) async {
    final response = await dio.post<Map<String, dynamic>>(
      '/pair',
      data: {
        'token': token,
        'device_id': deviceId,
        'device_name': deviceName,
        'platform': platform,
      },
    );
    return PairResponse.fromJson(response.data ?? {});
  }

  /// DELETE /api/v1/pair
  Future<void> unpair() async {
    await dio.delete('/pair');
  }

  /// POST /api/v1/text
  Future<String> sendText({
    required String content,
    String kind = 'text',
    String? clientId,
  }) async {
    final bytes = utf8.encode(content);
    if (bytes.length > maxTextSizeBytes) {
      throw ArgumentError(
        'Text size (${bytes.length} bytes) exceeds maximum limit of 1 MB',
      );
    }
    final id = clientId ?? const Uuid().v4();
    final response = await dio.post<Map<String, dynamic>>(
      '/text',
      data: {
        'kind': kind,
        'content': content,
        'client_id': id,
      },
    );
    return response.data?['id'] as String? ?? id;
  }

  /// POST /api/v1/upload/init
  Future<ChunkedUploadSession> initChunkedUpload({
    required String fileName,
    required int totalSize,
    required String mimeType,
    String? clientId,
  }) async {
    final response = await dio.post<Map<String, dynamic>>(
      '/upload/init',
      data: {
        'file_name': fileName,
        'total_size': totalSize,
        'mime': mimeType,
        'client_id': ?clientId,
      },
    );
    final data = response.data ?? {};
    return ChunkedUploadSession(
      uploadId: data['upload_id'] as String,
      chunkSize: (data['chunk_size'] as num?)?.toInt() ?? defaultChunkSizeBytes,
      receivedBytes: (data['received_bytes'] as num?)?.toInt() ?? 0,
      totalSize: (data['total_size'] as num?)?.toInt() ?? totalSize,
    );
  }

  /// GET /api/v1/upload/:id/status
  Future<int> getUploadReceivedBytes(String uploadId) async {
    final response = await dio.get<Map<String, dynamic>>('/upload/$uploadId/status');
    return (response.data?['received_bytes'] as num?)?.toInt() ?? 0;
  }

  /// POST /api/v1/upload/:id/complete
  Future<Map<String, dynamic>> completeChunkedUpload(String uploadId) async {
    final response = await dio.post<Map<String, dynamic>>('/upload/$uploadId/complete');
    return response.data ?? {};
  }

  /// DELETE /api/v1/upload/:id
  Future<void> cancelChunkedUpload(String uploadId) async {
    try {
      await dio.delete('/upload/$uploadId');
    } catch (_) {}
  }

  /// Uploads a file up to 400 MB.
  /// Files > 4 MB automatically use resumable chunked streaming (peak RAM ≤ 4 MB, per-chunk retry).
  /// Falls back to single-stream POST /api/v1/file if server does not support chunked uploads.
  Future<Map<String, dynamic>> sendFile({
    required File file,
    required String fileName,
    String? mimeType,
    String? clientId,
    bool preferChunked = true,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final length = await file.length();
    if (length > maxFileSizeBytes) {
      throw ArgumentError(
        'File size ($length bytes) exceeds maximum limit of 400 MB',
      );
    }
    final id = clientId ?? const Uuid().v4();
    final resolvedMime = mimeType ?? inferMimeType(fileName);

    if (preferChunked && length > chunkThresholdBytes) {
      try {
        return await _sendFileChunked(
          file: file,
          fileName: fileName,
          totalSize: length,
          mimeType: resolvedMime,
          clientId: id,
          onProgress: onProgress,
          cancelToken: cancelToken,
        );
      } on DioException catch (e) {
        // If server is older and returns 404/405 for /upload/init, fall back to legacy POST /file
        final status = e.response?.statusCode;
        if (status != 404 && status != 405) {
          rethrow;
        }
      }
    }

    final encodedFileName = Uri.encodeComponent(fileName);
    final response = await dio.post<Map<String, dynamic>>(
      '/file',
      data: file.openRead(),
      cancelToken: cancelToken,
      options: Options(
        headers: {
          HttpHeaders.contentLengthHeader: length,
          HttpHeaders.contentTypeHeader: resolvedMime,
          'X-File-Name': encodedFileName,
          'X-Client-Id': id,
        },
      ),
      onSendProgress: onProgress,
    );

    return response.data ?? {};
  }

  Future<Map<String, dynamic>> _sendFileChunked({
    required File file,
    required String fileName,
    required int totalSize,
    required String mimeType,
    required String clientId,
    void Function(int sent, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    final session = await initChunkedUpload(
      fileName: fileName,
      totalSize: totalSize,
      mimeType: mimeType,
      clientId: clientId,
    );

    int offset = session.receivedBytes;
    final chunkSize = session.chunkSize.clamp(256 * 1024, 8 * 1024 * 1024);
    onProgress?.call(offset, totalSize);

    final raf = await file.open(mode: FileMode.read);
    try {
      while (offset < totalSize) {
        if (cancelToken?.isCancelled ?? false) {
          await cancelChunkedUpload(session.uploadId);
          throw DioException.requestCancelled(
            requestOptions: RequestOptions(path: '/upload/${session.uploadId}'),
            reason: 'Upload cancelled by user',
          );
        }

        final remaining = totalSize - offset;
        final toRead = remaining < chunkSize ? remaining : chunkSize;

        int attempt = 0;
        while (true) {
          attempt++;
          try {
            await raf.setPosition(offset);
            final chunkBytes = await raf.read(toRead);
            final resp = await dio.put<Map<String, dynamic>>(
              '/upload/${session.uploadId}',
              queryParameters: {'offset': offset},
              data: Stream.fromIterable([chunkBytes]),
              cancelToken: cancelToken,
              options: Options(
                headers: {
                  HttpHeaders.contentLengthHeader: chunkBytes.length,
                  HttpHeaders.contentTypeHeader: 'application/octet-stream',
                  'X-Upload-Offset': offset,
                },
              ),
              onSendProgress: (sent, _) {
                onProgress?.call(offset + sent, totalSize);
              },
            );
            offset = (resp.data?['received_bytes'] as num?)?.toInt() ??
                (offset + chunkBytes.length);
            onProgress?.call(offset, totalSize);
            break;
          } on DioException catch (e) {
            final status = e.response?.statusCode;
            if (status == 409) {
              final serverOffset = (e.response?.data is Map)
                  ? ((e.response!.data as Map)['received_bytes'] as num?)?.toInt()
                  : null;
              final nextOffset =
                  serverOffset ?? await getUploadReceivedBytes(session.uploadId);
              if (nextOffset != offset) {
                offset = nextOffset;
                break;
              }
              if (attempt >= 4) rethrow;
              continue;
            }
            if (status != null && status >= 400 && status < 500) {
              rethrow;
            }
            if (e.type == DioExceptionType.cancel || attempt >= 4) {
              rethrow;
            }
            await Future.delayed(Duration(milliseconds: 400 * attempt));
            try {
              final serverOffset = await getUploadReceivedBytes(session.uploadId);
              if (serverOffset > offset) {
                offset = serverOffset;
                break;
              }
            } catch (_) {}
          }
        }
      }

      return await completeChunkedUpload(session.uploadId);
    } finally {
      await raf.close();
    }
  }

  static String inferMimeType(String fileName) {
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.mp4')) return 'video/mp4';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.txt')) return 'text/plain';
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.zip')) return 'application/zip';
    return 'application/octet-stream';
  }

  /// GET /api/v1/files/{id} — Streaming download with HTTP Range resume to a `.part` file
  /// followed by atomic rename. Peak RAM stays tiny even for 400 MB files.
  Future<void> downloadFile({
    required String fileId,
    required String destinationPath,
    void Function(int received, int total)? onProgress,
    CancelToken? cancelToken,
    int maxRetries = 3,
  }) async {
    final partFile = File('$destinationPath.part');
    final finalFile = File(destinationPath);
    await finalFile.parent.create(recursive: true);

    int attempt = 0;
    while (true) {
      attempt++;
      int existingBytes = await partFile.exists() ? await partFile.length() : 0;

      IOSink? sink;
      try {
        final headers = <String, dynamic>{};
        if (existingBytes > 0) {
          headers[HttpHeaders.rangeHeader] = 'bytes=$existingBytes-';
        }

        final response = await dio.get<ResponseBody>(
          '/files/$fileId',
          cancelToken: cancelToken,
          options: Options(
            responseType: ResponseType.stream,
            headers: headers,
            validateStatus: (code) => code != null && (code == 200 || code == 206 || code == 416),
          ),
        );

        final statusCode = response.statusCode ?? 200;
        if (statusCode == 416) {
          // Range invalid: wipe partial and retry fresh once
          if (await partFile.exists()) await partFile.delete();
          existingBytes = 0;
          if (attempt < maxRetries) continue;
          throw DioException.badResponse(
            statusCode: 416,
            requestOptions: response.requestOptions,
            response: response,
          );
        }

        final isResumed = statusCode == 206 && existingBytes > 0;
        if (!isResumed) {
          existingBytes = 0;
        }

        final contentLength =
            int.tryParse(response.headers.value(Headers.contentLengthHeader) ?? '') ?? -1;
        final totalBytes = contentLength >= 0 ? existingBytes + contentLength : -1;

        sink = partFile.openWrite(
          mode: isResumed ? FileMode.writeOnlyAppend : FileMode.writeOnly,
        );

        int received = existingBytes;
        await for (final chunk in response.data!.stream) {
          if (cancelToken?.isCancelled ?? false) {
            throw DioException.requestCancelled(
              requestOptions: response.requestOptions,
              reason: 'Download cancelled',
            );
          }
          sink.add(chunk);
          received += chunk.length;
          onProgress?.call(received, totalBytes);
        }

        await sink.flush();
        await sink.close();
        sink = null;

        if (await finalFile.exists()) {
          await finalFile.delete();
        }
        await partFile.rename(finalFile.path);
        return;
      } catch (e) {
        if (sink != null) {
          try {
            await sink.close();
          } catch (_) {}
        }
        if (e is DioException) {
          final code = e.response?.statusCode;
          if (e.type == DioExceptionType.cancel ||
              (code != null && code >= 400 && code < 500 && code != 416)) {
            rethrow;
          }
        }
        if (attempt >= maxRetries) {
          rethrow;
        }
        await Future.delayed(Duration(milliseconds: 500 * attempt));
      }
    }
  }
}
