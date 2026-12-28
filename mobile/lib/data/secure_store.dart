import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:uuid/uuid.dart';

/// Manages sensitive paired PC secrets and identifiers via FlutterSecureStorage
/// with an in-memory cache to eliminate slow Android Keystore IPC on every request.
class SecureStore {
  static const _keySelfDeviceId = 'self.device_id';
  static const _keyPcDeviceId = 'pc.device_id';
  static const _keyPcName = 'pc.name';
  static const _keyPcHost = 'pc.host';
  static const _keyPcAlternateHosts = 'pc.alternate_hosts';
  static const _keyPcCustomHost = 'pc.custom_host';
  static const _keyPcPort = 'pc.port';
  static const _keyPcFingerprint = 'pc.fingerprint';
  static const _keyPcSecret = 'pc.secret';
  static const _keyIsDevMode = 'pc.dev_mode';

  final FlutterSecureStorage _storage;
  final Map<String, String?> _cache = {};

  SecureStore({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage(
              aOptions: AndroidOptions(resetOnError: true),
            );

  Future<String?> _readCached(String key) async {
    if (_cache.containsKey(key)) {
      return _cache[key];
    }
    final val = await _storage.read(key: key);
    _cache[key] = val;
    return val;
  }

  Future<void> _writeCached(String key, String value) async {
    _cache[key] = value;
    await _storage.write(key: key, value: value);
  }

  Future<void> _deleteCached(String key) async {
    _cache.remove(key);
    await _storage.delete(key: key);
  }

  Future<String> getOrCreateSelfDeviceId() async {
    String? id = await _readCached(_keySelfDeviceId);
    if (id == null || id.isEmpty) {
      id = const Uuid().v4();
      await _writeCached(_keySelfDeviceId, id);
    }
    return id;
  }

  Future<String?> getPcDeviceId() => _readCached(_keyPcDeviceId);
  Future<String?> getPcName() => _readCached(_keyPcName);
  Future<String?> getPcHost() => _readCached(_keyPcHost);
  Future<String?> getCustomHost() => _readCached(_keyPcCustomHost);

  Future<List<String>> getAlternateHosts() async {
    final raw = await _readCached(_keyPcAlternateHosts);
    if (raw == null || raw.isEmpty) return const [];
    return raw
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
  }

  Future<void> setAlternateHosts(List<String> hosts) async {
    final seen = <String>{};
    final cleaned = <String>[];
    for (final h in hosts) {
      final t = h.trim();
      if (t.isNotEmpty && seen.add(t)) {
        cleaned.add(t);
      }
    }
    await _writeCached(_keyPcAlternateHosts, cleaned.join(','));
  }

  Future<void> setCustomHost(String? host) async {
    final trimmed = host?.trim() ?? '';
    if (trimmed.isEmpty) {
      await _deleteCached(_keyPcCustomHost);
    } else {
      await _writeCached(_keyPcCustomHost, trimmed);
    }
  }

  Future<int?> getPcPort() async {
    final str = await _readCached(_keyPcPort);
    return str != null ? int.tryParse(str) : null;
  }

  Future<String?> getPcFingerprint() => _readCached(_keyPcFingerprint);
  Future<String?> getPcSecret() => _readCached(_keyPcSecret);
  Future<bool> isDevMode() async {
    final v = await _readCached(_keyIsDevMode);
    return v == 'true';
  }

  Future<void> setDevMode(bool isDev) async {
    await _writeCached(_keyIsDevMode, isDev.toString());
  }

  Future<void> saveDevConfig({
    String host = '127.0.0.1',
    int port = 47821,
    String token = 'dev-token-clipsync',
  }) async {
    await Future.wait([
      _writeCached(_keyPcHost, host),
      _writeCached(_keyPcPort, port.toString()),
      _writeCached(_keyPcSecret, token),
      _writeCached(_keyPcName, 'Dev PC ($host:$port)'),
      _writeCached(_keyPcDeviceId, 'dev-pc-id'),
      _writeCached(_keyPcFingerprint, 'dev'),
      _writeCached(_keyIsDevMode, 'true'),
    ]);
  }

  Future<bool> isPaired() async {
    final secret = await getPcSecret();
    final host = await getPcHost();
    return secret != null && secret.isNotEmpty && host != null && host.isNotEmpty;
  }

  Future<void> savePairedPc({
    required String pcDeviceId,
    required String pcName,
    required String pcHost,
    required int pcPort,
    required String pcFingerprint,
    required String pcSecret,
    List<String> alternateHosts = const [],
  }) async {
    await Future.wait([
      _writeCached(_keyPcDeviceId, pcDeviceId),
      _writeCached(_keyPcName, pcName),
      _writeCached(_keyPcHost, pcHost),
      _writeCached(_keyPcPort, pcPort.toString()),
      _writeCached(_keyPcFingerprint, pcFingerprint),
      _writeCached(_keyPcSecret, pcSecret),
      if (alternateHosts.isNotEmpty) setAlternateHosts(alternateHosts),
    ]);
  }

  Future<void> updateHostAndPort({
    required String pcHost,
    required int pcPort,
    List<String>? alternateHosts,
  }) async {
    await Future.wait([
      _writeCached(_keyPcHost, pcHost),
      _writeCached(_keyPcPort, pcPort.toString()),
      if (alternateHosts != null && alternateHosts.isNotEmpty)
        setAlternateHosts(alternateHosts),
    ]);
  }

  Future<void> clearPairedPc() async {
    await Future.wait([
      _deleteCached(_keyPcDeviceId),
      _deleteCached(_keyPcName),
      _deleteCached(_keyPcHost),
      _deleteCached(_keyPcPort),
      _deleteCached(_keyPcFingerprint),
      _deleteCached(_keyPcSecret),
      _deleteCached(_keyPcAlternateHosts),
      _deleteCached(_keyPcCustomHost),
    ]);
  }
}
