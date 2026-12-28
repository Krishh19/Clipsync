import 'dart:async';
import 'dart:convert';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'models.dart';
import 'pinned_client.dart';

typedef WebSocketChannelFactory = WebSocketChannel Function(
  Uri uri, {
  Map<String, dynamic>? headers,
  dynamic customClient,
});

/// WebSocket client that connects to PC /events with certificate pinning,
/// auto-reconnect backoff, and optional host re-resolution across DNS/VPN/IP changes.
class EventsClient {
  String host;
  int port;
  final String fingerprint;
  final String secret;
  final void Function(WsEvent event)? onEvent;
  final void Function(Object error)? onError;
  final void Function(bool connected)? onConnectionChanged;
  final Future<({String host, int port})?> Function()? onResolveNeeded;
  final WebSocketChannelFactory? channelFactory;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _subscription;
  Timer? _reconnectTimer;
  bool _disposed = false;
  int _backoffSeconds = 1;
  int _consecutiveFailures = 0;

  EventsClient({
    required this.host,
    required this.port,
    required this.fingerprint,
    required this.secret,
    this.onEvent,
    this.onError,
    this.onConnectionChanged,
    this.onResolveNeeded,
    this.channelFactory,
  });

  int get backoffSeconds => _backoffSeconds;
  bool get isConnected => _channel != null && !_disposed;

  /// Calculates exponential backoff clamped between 1 and 30 seconds
  static int calculateNextBackoff(int current) => (current * 2).clamp(1, 30);

  void connect() {
    if (_disposed) return;
    _reconnectTimer?.cancel();

    try {
      final customHttpClient = PinnedClient.createHttpClient(
        fingerprint,
        connectionTimeout: const Duration(seconds: 6),
      );
      final formattedHost =
          host.contains(':') && !host.startsWith('[') ? '[$host]' : host;
      final uri = Uri.parse('wss://$formattedHost:$port/api/v1/events');

      final channel = channelFactory != null
          ? channelFactory!(
              uri,
              headers: {'Authorization': 'Bearer $secret'},
              customClient: customHttpClient,
            )
          : IOWebSocketChannel.connect(
              uri,
              headers: {'Authorization': 'Bearer $secret'},
              customClient: customHttpClient,
            );

      _channel = channel;
      // Prevent web_socket_channel 3.x from surfacing async connection failures
      // on `ready` as unhandled Dart errors; stream onError/onDone handle reconnect.
      unawaited(channel.ready.catchError((_) {}));

      _subscription = channel.stream.listen(
        (data) {
          _backoffSeconds = 1;
          _consecutiveFailures = 0;
          onConnectionChanged?.call(true);
          _handleMessage(data);
        },
        onError: (err) {
          onConnectionChanged?.call(false);
          onError?.call(err);
          _scheduleReconnect();
        },
        onDone: () {
          onConnectionChanged?.call(false);
          _scheduleReconnect();
        },
        cancelOnError: true,
      );
    } catch (e) {
      onConnectionChanged?.call(false);
      onError?.call(e);
      _scheduleReconnect();
    }
  }

  void _handleMessage(dynamic data) {
    try {
      final text = data.toString();
      final event = WsEvent.fromJsonString(text);

      if (event.type == 'ping') {
        sendPong();
      }

      onEvent?.call(event);
    } catch (_) {}
  }

  void sendPong() {
    _channel?.sink.add(jsonEncode({'type': 'pong'}));
  }

  void _scheduleReconnect() {
    if (_disposed) return;
    _subscription?.cancel();
    _subscription = null;
    _channel = null;

    _consecutiveFailures++;
    final delay = Duration(seconds: _backoffSeconds);
    _backoffSeconds = calculateNextBackoff(_backoffSeconds);

    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(delay, () async {
      if (_disposed) return;
      // After 2 failed attempts, race alternate LAN/VPN/custom hosts + mDNS + UDP
      if (_consecutiveFailures >= 2 && onResolveNeeded != null) {
        try {
          final updated = await onResolveNeeded!();
          if (updated != null && !_disposed) {
            host = updated.host;
            port = updated.port;
            _backoffSeconds = 1;
          }
        } catch (_) {}
      }
      if (!_disposed) {
        connect();
      }
    });
  }

  void resetBackoff() {
    _backoffSeconds = 1;
    _consecutiveFailures = 0;
  }

  void dispose() {
    _disposed = true;
    _reconnectTimer?.cancel();
    _subscription?.cancel();
    _subscription = null;
    _channel?.sink.close();
    _channel = null;
  }
}
