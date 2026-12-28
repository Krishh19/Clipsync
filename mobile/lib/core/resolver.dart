import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:nsd/nsd.dart' as nsd;

import '../data/secure_store.dart';
import 'api_client.dart';
import 'models.dart';

const int udpDiscoveryPort = 47822;
const String udpDiscoveryMagic = 'CLIPSYNC_DISCOVER_V1';

class ResolvedHost {
  final String host;
  final int port;
  final String deviceId;
  final String name;
  final List<String> alternateHosts;

  const ResolvedHost({
    required this.host,
    required this.port,
    required this.deviceId,
    required this.name,
    this.alternateHosts = const [],
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ResolvedHost &&
          runtimeType == other.runtimeType &&
          host == other.host &&
          port == other.port &&
          deviceId == other.deviceId &&
          name == other.name;

  @override
  int get hashCode =>
      host.hashCode ^ port.hashCode ^ deviceId.hashCode ^ name.hashCode;

  @override
  String toString() => 'ResolvedHost($host:$port, id=$deviceId, name=$name)';
}

/// Represents an mDNS or UDP discovered service candidate
class DiscoveredService {
  final String? host;
  final int? port;
  final Map<String, Uint8List?>? txt;
  final String? name;
  final List<String> extraHosts;

  const DiscoveredService({
    this.host,
    this.port,
    this.txt,
    this.name,
    this.extraHosts = const [],
  });

  /// Convenience constructor for testing with String TXT records
  factory DiscoveredService.fromTxtStrings({
    String? host,
    int? port,
    String? name,
    Map<String, String>? txtStrings,
    List<String> extraHosts = const [],
  }) {
    final Map<String, Uint8List?>? txt = txtStrings?.map(
      (k, v) => MapEntry(k, Uint8List.fromList(utf8.encode(v))),
    );
    return DiscoveredService(
      host: host,
      port: port,
      name: name,
      txt: txt,
      extraHosts: extraHosts,
    );
  }

  /// Extracts the 'id' field from mDNS TXT record if present
  String? get txtDeviceId {
    final bytes = txt?['id'];
    if (bytes == null) return null;
    return utf8.decode(bytes, allowMalformed: true).trim();
  }

  /// Extracts the 'name' field from mDNS TXT record if present
  String? get txtDeviceName {
    final bytes = txt?['name'];
    if (bytes == null) return null;
    return utf8.decode(bytes, allowMalformed: true).trim();
  }

  /// Extracts optional comma-separated 'hosts' TXT field (LAN + VPN IPs).
  List<String> get txtHosts {
    final bytes = txt?['hosts'];
    if (bytes == null) return const [];
    return utf8
        .decode(bytes, allowMalformed: true)
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
  }
}

typedef HostProbe = Future<ServerInfo?> Function(
  String host,
  int port,
  String fingerprint,
);

typedef MdnsDiscoveryStream = Stream<DiscoveredService> Function({
  Duration timeout,
});

typedef UdpDiscoveryFn = Future<List<DiscoveredService>> Function({
  String? targetDeviceId,
  Duration timeout,
});

class PcResolver {
  /// Races a list of hosts simultaneously against pinned TLS `/info`.
  /// First candidate matching [targetDeviceId] wins immediately (milliseconds on LAN or VPN!).
  static Future<ResolvedHost?> raceHosts({
    required List<String> hosts,
    required int port,
    required String targetDeviceId,
    required String fingerprint,
    required Duration timeout,
    required HostProbe probe,
  }) async {
    final seen = <String>{};
    final candidates = <String>[];
    for (final h in hosts) {
      final t = h.trim();
      if (t.isNotEmpty && seen.add(t)) {
        candidates.add(t);
      }
    }
    if (candidates.isEmpty || port <= 0) return null;

    final completer = Completer<ResolvedHost?>();
    int remaining = candidates.length;

    final timer = Timer(timeout, () {
      if (!completer.isCompleted) {
        completer.complete(null);
      }
    });

    for (final host in candidates) {
      () async {
        try {
          final info = await probe(host, port, fingerprint).timeout(timeout);
          if (!completer.isCompleted &&
              info != null &&
              (targetDeviceId.isEmpty || info.deviceId == targetDeviceId)) {
            timer.cancel();
            completer.complete(ResolvedHost(
              host: host,
              port: port,
              deviceId: info.deviceId,
              name: info.name,
              alternateHosts: _mergeHosts(candidates, info.hosts),
            ));
          }
        } catch (_) {
          // Candidate unreachable on current network/DNS/VPN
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

  /// Resolves the PC address across LAN, custom DNS, and VPN networks:
  /// Stage 1: Race customHost + cachedHost + alternateHosts in parallel (1.5s timeout).
  /// Stage 2: Run mDNS (_clipsync._tcp) AND UDP broadcast discovery (port 47822) in parallel.
  ///          Verify via pinned TLS /info and persist winning host + alternate hosts.
  /// Stage 3: Returns null if unreachable.
  static Future<ResolvedHost?> resolvePc({
    required String targetDeviceId,
    required String fingerprint,
    String? cachedHost,
    int? cachedPort,
    List<String> alternateHosts = const [],
    String? customHost,
    SecureStore? secureStore,
    Duration stage1Timeout = const Duration(milliseconds: 1500),
    Duration stage2Timeout = const Duration(seconds: 5),
    HostProbe? probeHost,
    MdnsDiscoveryStream? mdnsStream,
    UdpDiscoveryFn? udpDiscovery,
  }) async {
    final probe = probeHost ?? _defaultProbeHost;

    String? hostToTry = cachedHost;
    int? portToTry = cachedPort;
    String? customToTry = customHost;
    var alternates = List<String>.from(alternateHosts);

    if (secureStore != null) {
      hostToTry ??= await secureStore.getPcHost();
      portToTry ??= await secureStore.getPcPort();
      customToTry ??= await secureStore.getCustomHost();
      if (alternates.isEmpty) {
        alternates = await secureStore.getAlternateHosts();
      }
    }

    // ==========================================
    // Stage 1: Parallel race of custom + cached + alternate LAN/VPN hosts
    // ==========================================
    final stage1Candidates = _mergeHosts(
      [
        if (customToTry != null && customToTry.isNotEmpty) customToTry,
        if (hostToTry != null && hostToTry.isNotEmpty) hostToTry,
      ],
      alternates,
    );

    if (stage1Candidates.isNotEmpty && portToTry != null && portToTry > 0) {
      final hit = await raceHosts(
        hosts: stage1Candidates,
        port: portToTry,
        targetDeviceId: targetDeviceId,
        fingerprint: fingerprint,
        timeout: stage1Timeout,
        probe: probe,
      );
      if (hit != null) {
        if (secureStore != null &&
            (hit.host != hostToTry || hit.alternateHosts.length > alternates.length)) {
          try {
            await secureStore.updateHostAndPort(
              pcHost: hit.host,
              pcPort: hit.port,
              alternateHosts: hit.alternateHosts,
            );
          } catch (_) {}
        }
        return hit;
      }
    }

    // ==========================================
    // Stage 2: Parallel mDNS + UDP Broadcast discovery fallback
    // ==========================================
    try {
      final streamBuilder = mdnsStream ?? _defaultMdnsStream;
      final udpFn = udpDiscovery ?? (mdnsStream != null ? null : _defaultUdpDiscovery);

      final completer = Completer<ResolvedHost?>();
      StreamSubscription<DiscoveredService>? subscription;
      Timer? timer;
      int activeProbes = 0;
      bool isStreamDone = false;
      bool isUdpDone = udpFn == null;

      void checkDone() {
        if (isStreamDone && isUdpDone && activeProbes == 0 && !completer.isCompleted) {
          timer?.cancel();
          subscription?.cancel();
          completer.complete(null);
        }
      }

      Future<void> probeService(DiscoveredService service) async {
        if (completer.isCompleted) return;
        final port = service.port;
        if (port == null || port <= 0) return;

        final txtId = service.txtDeviceId;
        if (txtId != null && txtId.isNotEmpty && txtId != targetDeviceId) {
          return;
        }

        final candidateList = _mergeHosts(
          [
            if (service.host != null && service.host!.isNotEmpty) service.host!,
          ],
          _mergeHosts(service.extraHosts, service.txtHosts),
        );
        if (candidateList.isEmpty) return;

        activeProbes++;
        try {
          final hit = await raceHosts(
            hosts: candidateList,
            port: port,
            targetDeviceId: targetDeviceId,
            fingerprint: fingerprint,
            timeout: stage1Timeout,
            probe: probe,
          );
          if (!completer.isCompleted && hit != null) {
            timer?.cancel();
            subscription?.cancel();

            if (secureStore != null) {
              try {
                await secureStore.updateHostAndPort(
                  pcHost: hit.host,
                  pcPort: hit.port,
                  alternateHosts: hit.alternateHosts,
                );
              } catch (_) {}
            }

            completer.complete(hit);
          }
        } finally {
          activeProbes--;
          checkDone();
        }
      }

      timer = Timer(stage2Timeout, () {
        if (!completer.isCompleted) {
          subscription?.cancel();
          completer.complete(null);
        }
      });

      final stream = streamBuilder(timeout: stage2Timeout);
      subscription = stream.listen(
        (service) {
          unawaited(probeService(service));
        },
        onError: (_) {},
        onDone: () {
          isStreamDone = true;
          checkDone();
        },
        cancelOnError: false,
      );

      if (udpFn != null) {
        unawaited(() async {
          try {
            final results = await udpFn(
              targetDeviceId: targetDeviceId,
              timeout: stage2Timeout,
            );
            for (final svc in results) {
              if (completer.isCompleted) break;
              await probeService(svc);
            }
          } catch (_) {
          } finally {
            isUdpDone = true;
            checkDone();
          }
        }());
      }

      return await completer.future;
    } catch (_) {
      return null;
    }
  }

  static List<String> _mergeHosts(List<String> first, List<String> second) {
    final seen = <String>{};
    final out = <String>[];
    for (final h in [...first, ...second]) {
      final t = h.trim();
      if (t.isNotEmpty && seen.add(t)) {
        out.add(t);
      }
    }
    return out;
  }

  static Future<ServerInfo?> _defaultProbeHost(
    String host,
    int port,
    String fingerprint,
  ) async {
    try {
      final client = ApiClient.fromConfig(
        host: host,
        port: port,
        fingerprint: fingerprint,
      );
      return await client.getInfo();
    } catch (_) {
      return null;
    }
  }

  /// Sends a LAN UDP broadcast probe on port 47822 (works even when mDNS/DNS multicast fails).
  static Future<List<DiscoveredService>> _defaultUdpDiscovery({
    String? targetDeviceId,
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final found = <DiscoveredService>[];
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.broadcastEnabled = true;

      final message = (targetDeviceId != null && targetDeviceId.isNotEmpty)
          ? '$udpDiscoveryMagic $targetDeviceId'
          : udpDiscoveryMagic;
      final payload = utf8.encode(message);

      // Send broadcast + fast unicast /24 UDP sweep on local IPv4 subnets.
      // Unicast UDP bypasses router multicast/broadcast filters, custom DNS, and mDNS blocks.
      final broadcastTargets = <InternetAddress>{InternetAddress('255.255.255.255')};
      final unicastTargets = <InternetAddress>[];
      try {
        final ifaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
        for (final iface in ifaces) {
          final lower = iface.name.toLowerCase();
          if (lower.contains('tun') || lower.contains('vgate') || lower.contains('rmnet')) {
            continue;
          }
          for (final addr in iface.addresses) {
            if (addr.isLoopback) continue;
            final parts = addr.address.split('.');
            if (parts.length == 4) {
              final prefix = '${parts[0]}.${parts[1]}.${parts[2]}';
              broadcastTargets.add(InternetAddress('$prefix.255'));
              // Sweep private RFC 1918 /24 subnet hosts (tiny 57-byte packets, <20 ms total)
              final isPrivate = parts[0] == '192' ||
                  parts[0] == '10' ||
                  (parts[0] == '172' &&
                      (int.tryParse(parts[1]) ?? 0) >= 16 &&
                      (int.tryParse(parts[1]) ?? 0) <= 31);
              if (isPrivate && unicastTargets.length < 512) {
                for (int hostOctet = 1; hostOctet <= 254; hostOctet++) {
                  final candidate = '$prefix.$hostOctet';
                  if (candidate != addr.address) {
                    unicastTargets.add(InternetAddress(candidate));
                  }
                }
              }
            }
          }
        }
      } catch (_) {}

      final done = Completer<void>();
      final sub = socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = socket?.receive();
        if (dg == null) return;
        try {
          final json = jsonDecode(utf8.decode(dg.data)) as Map<String, dynamic>;
          final id = json['id'] as String? ?? '';
          final name = json['name'] as String? ?? '';
          final port = (json['port'] as num?)?.toInt();
          final hosts = (json['hosts'] as List?)
                  ?.map((e) => e.toString())
                  .where((e) => e.isNotEmpty)
                  .toList() ??
              const <String>[];
          found.add(DiscoveredService.fromTxtStrings(
            host: dg.address.address,
            port: port,
            name: name,
            txtStrings: {'id': id, 'name': name},
            extraHosts: hosts,
          ));
          if (targetDeviceId != null && targetDeviceId.isNotEmpty && id == targetDeviceId) {
            if (!done.isCompleted) done.complete();
          }
        } catch (_) {}
      });

      for (final target in broadcastTargets) {
        try {
          socket.send(payload, target, udpDiscoveryPort);
        } catch (_) {}
      }
      for (final target in unicastTargets) {
        if (done.isCompleted) break;
        try {
          socket.send(payload, target, udpDiscoveryPort);
        } catch (_) {}
      }

      await done.future.timeout(timeout, onTimeout: () {});
      await sub.cancel();
    } catch (_) {
    } finally {
      socket?.close();
    }
    return found;
  }

  static Stream<DiscoveredService> _defaultMdnsStream({
    Duration timeout = const Duration(seconds: 5),
  }) {
    late StreamController<DiscoveredService> controller;
    nsd.Discovery? discovery;

    controller = StreamController<DiscoveredService>(
      onListen: () async {
        try {
          discovery =
              await nsd.startDiscovery('_clipsync._tcp', autoResolve: true);
          discovery?.addServiceListener((service, status) {
            if (status == nsd.ServiceStatus.found && !controller.isClosed) {
              controller.add(DiscoveredService(
                host: service.host,
                port: service.port,
                txt: service.txt,
                name: service.name,
              ));
            }
          });

          for (final s in discovery?.services ?? <nsd.Service>[]) {
            if (!controller.isClosed) {
              controller.add(DiscoveredService(
                host: s.host,
                port: s.port,
                txt: s.txt,
                name: s.name,
              ));
            }
          }
        } catch (e) {
          if (!controller.isClosed) {
            controller.addError(e);
          }
        }
      },
      onCancel: () async {
        if (discovery != null) {
          try {
            await nsd.stopDiscovery(discovery!);
          } catch (_) {}
        }
      },
    );

    return controller.stream;
  }
}
