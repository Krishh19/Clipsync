import 'dart:convert';
export 'loop_prevention.dart';
export 'pairing_models.dart';

/// Information returned by GET /api/v1/info
class ServerInfo {
  final String name;
  final String deviceId;
  final int protocol;
  final List<String> hosts;
  final int maxFileSizeMb;
  final List<String> capabilities;

  const ServerInfo({
    required this.name,
    required this.deviceId,
    required this.protocol,
    this.hosts = const [],
    this.maxFileSizeMb = 400,
    this.capabilities = const [],
  });

  bool get supportsChunkedUpload => capabilities.contains('chunked_upload_v1');
  bool get supportsRangeDownload => capabilities.contains('range_download_v1');

  factory ServerInfo.fromJson(Map<String, dynamic> json) {
    final rawHosts = json['hosts'];
    final hosts = rawHosts is List
        ? rawHosts
            .map((e) => e.toString().trim())
            .where((e) => e.isNotEmpty)
            .toList()
        : const <String>[];
    final rawCaps = json['capabilities'];
    final caps = rawCaps is List
        ? rawCaps.map((e) => e.toString()).toList()
        : const <String>[];
    return ServerInfo(
      name: json['name'] as String? ?? '',
      deviceId: json['device_id'] as String? ?? '',
      protocol: json['protocol'] as int? ?? 1,
      hosts: hosts,
      maxFileSizeMb: (json['max_file_size_mb'] as num?)?.toInt() ?? 400,
      capabilities: caps,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'device_id': deviceId,
        'protocol': protocol,
        if (hosts.isNotEmpty) 'hosts': hosts,
        'max_file_size_mb': maxFileSizeMb,
        if (capabilities.isNotEmpty) 'capabilities': capabilities,
      };
}

/// Response returned by POST /api/v1/pair
class PairResponse {
  final String deviceSecret;
  final String serverDeviceId;
  final String serverName;

  const PairResponse({
    required this.deviceSecret,
    required this.serverDeviceId,
    required this.serverName,
  });

  factory PairResponse.fromJson(Map<String, dynamic> json) {
    return PairResponse(
      deviceSecret: json['device_secret'] as String? ?? '',
      serverDeviceId: json['server_device_id'] as String? ?? '',
      serverName: json['server_name'] as String? ?? '',
    );
  }
}

/// Item transferred or queued
class TransferItem {
  final String id;
  final String direction; // 'in' or 'out'
  final String kind; // 'text', 'link', 'image', 'video', 'file'
  final String label;
  final String? content; // for text
  final String? filePath; // for file
  final int size;
  final String status; // 'queued', 'sending', 'done', 'failed'
  final double progress; // 0.0 to 1.0
  final String? error;
  final int createdAt;

  const TransferItem({
    required this.id,
    required this.direction,
    required this.kind,
    required this.label,
    this.content,
    this.filePath,
    required this.size,
    required this.status,
    this.progress = 0.0,
    this.error,
    required this.createdAt,
  });

  TransferItem copyWith({
    String? status,
    double? progress,
    String? error,
  }) {
    return TransferItem(
      id: id,
      direction: direction,
      kind: kind,
      label: label,
      content: content,
      filePath: filePath,
      size: size,
      status: status ?? this.status,
      progress: progress ?? this.progress,
      error: error ?? this.error,
      createdAt: createdAt,
    );
  }
}

/// WebSocket incoming event
class WsEvent {
  final String type;
  final Map<String, dynamic> data;

  const WsEvent({required this.type, required this.data});

  factory WsEvent.fromJsonString(String raw) {
    final decoded = jsonDecode(raw) as Map<String, dynamic>;
    final type = decoded['type'] as String? ?? 'unknown';
    return WsEvent(type: type, data: decoded);
  }
}
