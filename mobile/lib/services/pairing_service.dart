import 'dart:async';
import 'package:dio/dio.dart';

import '../core/api_client.dart';
import '../core/models.dart';
import '../core/pinned_client.dart';
import '../data/secure_store.dart';

class PairingService {
  final SecureStore secureStore;
  final ApiClient Function({
    required String host,
    required int port,
    required String fingerprint,
    String? deviceSecret,
  })? clientFactory;

  PairingService({
    required this.secureStore,
    this.clientFactory,
  });

  /// Races all advertised hosts (LAN, VPN/Tailscale, custom DNS) in parallel,
  /// picks the first reachable endpoint matching the pinned certificate fingerprint,
  /// completes the one-time token pairing exchange, and persists all alternate hosts.
  Future<PairResult> pairWithPayload(
    PairQrPayload payload, {
    String phoneName = 'Android Phone',
  }) async {
    final candidates = payload.allHosts;
    try {
      String selectedHost = payload.host;
      ApiClient client;
      ServerInfo info;

      if (candidates.length > 1) {
        final winner = await _racePairingHosts(
          candidates: candidates,
          port: payload.port,
          fingerprint: payload.fingerprint,
          expectedDeviceId: payload.serverDeviceId,
        );
        if (winner == null) {
          return PairResult.failure(
            'Cannot reach PC on any advertised address (${candidates.join(', ')}):${payload.port}.\n'
            '• Same Wi-Fi or shared Tailscale/WireGuard VPN required\n'
            '• Check Windows Firewall allows TCP ${payload.port}',
          );
        }
        selectedHost = winner.$1;
        client = winner.$2;
        info = winner.$3;
      } else {
        client = _createClient(
          host: payload.host,
          port: payload.port,
          fingerprint: payload.fingerprint,
        );
        info = await client.getInfo();
      }

      // Verify server device ID if provided in payload
      if (payload.serverDeviceId.isNotEmpty &&
          info.deviceId.isNotEmpty &&
          info.deviceId != payload.serverDeviceId) {
        return PairResult.failure(
          'Server device ID mismatch: expected ${payload.serverDeviceId}, got ${info.deviceId}',
        );
      }

      // Get or create self device ID
      final selfId = await secureStore.getOrCreateSelfDeviceId();

      // POST /pair exchanging one-time token for device secret
      final pairResponse = await client.pair(
        token: payload.token,
        deviceId: selfId,
        deviceName: phoneName,
        platform: 'android',
      );

      if (pairResponse.deviceSecret.isEmpty) {
        return const PairResult.failure('Server returned empty device secret');
      }

      final serverName = pairResponse.serverName.isNotEmpty
          ? pairResponse.serverName
          : (info.name.isNotEmpty ? info.name : payload.serverName);

      final serverDeviceId = pairResponse.serverDeviceId.isNotEmpty
          ? pairResponse.serverDeviceId
          : (info.deviceId.isNotEmpty ? info.deviceId : payload.serverDeviceId);

      // Persist winning host + all alternate LAN/VPN/custom hosts
      final mergedAlternates = <String>{
        selectedHost,
        ...candidates,
        ...info.hosts,
      }.toList();

      await secureStore.savePairedPc(
        pcDeviceId: serverDeviceId,
        pcName: serverName,
        pcHost: selectedHost,
        pcPort: payload.port,
        pcFingerprint: payload.fingerprint,
        pcSecret: pairResponse.deviceSecret,
        alternateHosts: mergedAlternates,
      );

      return PairResult.success(
        serverName: serverName,
        serverDeviceId: serverDeviceId,
      );
    } catch (e) {
      if (e is DioException) {
        final statusCode = e.response?.statusCode;
        final errorData = e.response?.data;
        if (statusCode == 401) {
          final msg = errorData is Map && errorData['error'] is Map
              ? errorData['error']['message'] as String?
              : 'Invalid or expired pairing token';
          return PairResult.failure(msg ?? 'Pairing failed: 401 Unauthorized');
        }
        if (statusCode == 429) {
          return const PairResult.failure('Too many pairing attempts. Please wait 1 minute.');
        }
        final errStr = '${e.message ?? ''} ${e.error ?? ''}';
        if (errStr.contains('No route to host') || errStr.contains('errno = 113')) {
          return PairResult.failure(
            'Cannot reach PC at ${candidates.join(', ')}:${payload.port} (No route to host).\n'
            '• Ensure Phone & PC share the same Wi-Fi or mesh VPN (Tailscale/WireGuard)\n'
            '• Set Windows Wi-Fi to Private or allow ClipSync in Windows Firewall',
          );
        }
        if (e.type == DioExceptionType.connectionTimeout || errStr.contains('timed out')) {
          return PairResult.failure(
            'Connection timed out to ${candidates.join(', ')}:${payload.port}. '
            'Check that Windows Firewall allows TCP port ${payload.port}.',
          );
        }
        if (errStr.contains('Connection refused')) {
          return PairResult.failure(
            'Connection refused at ${candidates.join(', ')}:${payload.port}. '
            'Make sure ClipSync Desktop is running.',
          );
        }
      }
      return PairResult.failure(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<(String, ApiClient, ServerInfo)?> _racePairingHosts({
    required List<String> candidates,
    required int port,
    required String fingerprint,
    required String expectedDeviceId,
  }) async {
    final completer = Completer<(String, ApiClient, ServerInfo)?>();
    int remaining = candidates.length;

    final timer = Timer(const Duration(seconds: 6), () {
      if (!completer.isCompleted) {
        completer.complete(null);
      }
    });

    for (final host in candidates) {
      () async {
        try {
          final client = _createClient(
            host: host,
            port: port,
            fingerprint: fingerprint,
          );
          final info = await client.getInfo().timeout(const Duration(seconds: 5));
          if (!completer.isCompleted) {
            if (expectedDeviceId.isNotEmpty &&
                info.deviceId.isNotEmpty &&
                info.deviceId != expectedDeviceId) {
              // Keep checking other candidates, though return mismatch if none match
              return;
            }
            timer.cancel();
            completer.complete((host, client, info));
          }
        } catch (_) {
        } finally {
          remaining--;
          if (remaining == 0 && !completer.isCompleted) {
            timer.cancel();
            completer.complete(null);
          }
        }
      }();
    }

    return completer.future;
  }

  /// Unpairs the phone: sends DELETE /pair to PC, drops cached TLS pools, and clears credentials
  Future<void> unpair() async {
    try {
      final host = await secureStore.getPcHost();
      final port = await secureStore.getPcPort();
      final fp = await secureStore.getPcFingerprint();
      final secret = await secureStore.getPcSecret();

      if (host != null && port != null && fp != null && secret != null) {
        final client = _createClient(
          host: host,
          port: port,
          fingerprint: fp,
          deviceSecret: secret,
        );
        await client.unpair();
      }
    } catch (_) {
      // Best-effort remote unpair
    } finally {
      PinnedClient.clearCache();
      await secureStore.clearPairedPc();
    }
  }

  ApiClient _createClient({
    required String host,
    required int port,
    required String fingerprint,
    String? deviceSecret,
  }) {
    if (clientFactory != null) {
      return clientFactory!(
        host: host,
        port: port,
        fingerprint: fingerprint,
        deviceSecret: deviceSecret,
      );
    }
    return ApiClient.fromConfig(
      host: host,
      port: port,
      fingerprint: fingerprint,
      deviceSecret: deviceSecret,
    );
  }
}
