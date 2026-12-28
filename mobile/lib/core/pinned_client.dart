import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';

/// Factory & cache for certificate-pinned HttpClient and Dio instances.
/// Reusing connections keeps TLS 1.3 sessions warm, cutting latency and GC/memory churn.
class PinnedClient {
  static final Map<String, Dio> _dioCache = {};
  static const int _maxCachedClients = 8;

  /// Verifies whether [certDerBytes] matches [expectedFingerprint] using SHA-256.
  static bool verifyCertificateBytes(
    List<int> certDerBytes,
    String expectedFingerprint,
  ) {
    final normalizedExpected =
        expectedFingerprint.replaceAll(':', '').replaceAll(' ', '').toLowerCase();
    final digest = sha256.convert(certDerBytes);
    final actualFingerprint = digest.toString().toLowerCase();
    return actualFingerprint == normalizedExpected;
  }

  /// Builds a raw [HttpClient] that verifies the server's DER certificate SHA-256 fingerprint.
  static HttpClient createHttpClient(
    String expectedFingerprint, {
    Duration connectionTimeout = const Duration(seconds: 6),
    Duration idleTimeout = const Duration(seconds: 30),
  }) {
    final client = HttpClient(
      context: SecurityContext(withTrustedRoots: false),
    );
    client.connectionTimeout = connectionTimeout;
    client.idleTimeout = idleTimeout;
    client.maxConnectionsPerHost = 4;

    client.badCertificateCallback =
        (X509Certificate cert, String host, int port) {
      return verifyCertificateBytes(cert.der, expectedFingerprint);
    };

    return client;
  }

  /// Returns a cached/reusable [Dio] instance configured with certificate pinning and keep-alive.
  static Dio createDio({
    required String baseUrl,
    required String expectedFingerprint,
    String? bearerToken,
    Duration connectTimeout = const Duration(seconds: 6),
    Duration sendTimeout = const Duration(minutes: 2),
    Duration receiveTimeout = const Duration(minutes: 2),
    bool useCache = true,
  }) {
    final cacheKey = '$baseUrl|$expectedFingerprint|${bearerToken ?? ''}';
    if (useCache) {
      final cached = _dioCache[cacheKey];
      if (cached != null) {
        return cached;
      }
    }

    final dio = Dio(
      BaseOptions(
        baseUrl: baseUrl,
        connectTimeout: connectTimeout,
        sendTimeout: sendTimeout,
        receiveTimeout: receiveTimeout,
        headers: {
          if (bearerToken != null && bearerToken.isNotEmpty)
            'Authorization': 'Bearer $bearerToken',
        },
      ),
    );

    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () => createHttpClient(
        expectedFingerprint,
        connectionTimeout: connectTimeout,
      ),
    );

    if (useCache) {
      if (_dioCache.length >= _maxCachedClients) {
        final oldestKey = _dioCache.keys.first;
        _dioCache.remove(oldestKey)?.close(force: false);
      }
      _dioCache[cacheKey] = dio;
    }

    return dio;
  }

  /// Drops cached HTTP pools (e.g. on unpair or network switch).
  static void clearCache() {
    for (final dio in _dioCache.values) {
      dio.close(force: true);
    }
    _dioCache.clear();
  }
}
